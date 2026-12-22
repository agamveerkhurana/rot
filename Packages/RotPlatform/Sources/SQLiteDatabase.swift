import RotCore
import Foundation
import SQLite3
import os

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SQLiteValue: Sendable, Equatable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

public struct StoredTurn: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let conversationId: String
    public let role: String
    public let title: String
    public let content: String
    public let screenFree: Bool
    public let screenContextMode: ScreenContextMode
    public let source: String
    public let modelId: String?
    public let createdAt: Double
}

public struct JobRunRecord: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let scheduleId: String?
    public let sessionId: String
    public let kind: String
    public let state: JobState
    public let prompt: String
    public let screenFree: Bool
    public let allowCloud: Bool
    public let maxRiskTier: RiskTier
    public let resultSummary: String?
    public let errorCode: String?
    public let errorMessage: String?
    public let createdAt: Double
}

public struct JobEventRecord: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let jobRunId: String
    public let seq: Int64
    public let eventType: String
    public let riskTier: RiskTier
    public let payloadJSON: String
    public let createdAt: Double
}

/// Zero-dependency system SQLite3 WAL + FTS5 database owning the unified v2 DDL (C2).
public actor SQLiteDatabase {
    private nonisolated(unsafe) var db: OpaquePointer?
    public let path: String

    private nonisolated let epoch = OSAllocatedUnfairLock(initialState: UUID())
    public nonisolated var memoryGeneration: UUID { epoch.withLock { $0 } }

    @discardableResult
    public nonisolated func invalidateMemoryWrites() -> UUID {
        epoch.withLock { $0 = UUID(); return $0 }
    }

    /// No suspension is possible between BEGIN and COMMIT. Forget and final commit
    /// share a short lock so a writer can never cross the generation boundary.
    public func memoryTransaction<T: Sendable>(
        generation: UUID, _ body: @Sendable (isolated SQLiteDatabase) throws -> T
    ) throws -> T {
        try Task.checkCancellation()
        guard generation == memoryGeneration else { throw CancellationError() }
        try executeScript("BEGIN IMMEDIATE;")
        do {
            let result = try body(self)
            let handle = try requireDB()
            try epoch.withLockUnchecked { current in
                try Task.checkCancellation()
                guard current == generation else { throw CancellationError() }
                try Self.executeScriptStatic("COMMIT;", on: handle)
            }
            return result
        } catch {
            try? executeScript("ROLLBACK;")
            throw error
        }
    }

    public init(url: URL) throws {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }
        self.path = url.path
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close_v2(handle) }
            throw AppError(code: .storageFailed, userMessage: "Could not open local database.", technicalDetail: msg)
        }
        self.db = handle
        do {
            try Self.configurePragmas(on: handle, isInMemory: false)
            try Self.migrate(on: handle)
        } catch {
            sqlite3_close_v2(handle)
            self.db = nil
            throw error
        }
    }

    public init(inMemory: Bool = true) throws {
        self.path = ":memory:"
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(":memory:", &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close_v2(handle) }
            throw AppError(code: .storageFailed, userMessage: "Could not open in-memory database.", technicalDetail: msg)
        }
        self.db = handle
        do {
            try Self.configurePragmas(on: handle, isInMemory: true)
            try Self.migrate(on: handle)
        } catch {
            sqlite3_close_v2(handle)
            self.db = nil
            throw error
        }
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    public func close() {
        if let handle = db {
            sqlite3_close_v2(handle)
            db = nil
        }
    }

    private static func configurePragmas(on handle: OpaquePointer, isInMemory: Bool) throws {
        if !isInMemory {
            try executeScriptStatic("PRAGMA journal_mode = WAL;", on: handle)
        }
        try executeScriptStatic("""
            PRAGMA foreign_keys = ON;
            PRAGMA busy_timeout = 5000;
            PRAGMA synchronous = NORMAL;
        """, on: handle)
    }

    private func requireDB() throws -> OpaquePointer {
        guard let db else {
            throw AppError(code: .storageFailed, userMessage: "Database connection is closed.")
        }
        return db
    }

    private static func lastError(_ handle: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(handle))
    }

    public func executeScript(_ sql: String) throws {
        try Self.executeScriptStatic(sql, on: try requireDB())
    }

    private static func executeScriptStatic(_ sql: String, on handle: OpaquePointer) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if status != SQLITE_OK {
            let detail = errMsg.map { String(cString: $0) } ?? lastError(handle)
            if let errMsg { sqlite3_free(errMsg) }
            throw AppError(code: .storageFailed, userMessage: "Database schema operation failed.", technicalDetail: detail)
        }
    }

    public func execute(_ sql: String, bindings: [SQLiteValue] = []) throws {
        try Self.executeStatic(sql, bindings: bindings, on: try requireDB())
    }

    private static func executeStatic(_ sql: String, bindings: [SQLiteValue], on handle: OpaquePointer) throws {
        let stmt = try prepareStatic(sql, on: handle)
        defer { sqlite3_finalize(stmt) }
        try bindStatic(bindings, to: stmt, on: handle)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw AppError(code: .storageFailed, userMessage: "Database write failed.", technicalDetail: lastError(handle))
        }
    }

    public func query(_ sql: String, bindings: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        try Self.queryStatic(sql, bindings: bindings, on: try requireDB())
    }

    private static func queryStatic(_ sql: String, bindings: [SQLiteValue], on handle: OpaquePointer) throws -> [[String: SQLiteValue]] {
        var rows: [[String: SQLiteValue]] = []
        try scanStatic(sql, bindings: bindings, on: handle) { rows.append($0) }
        return rows
    }

    public func readSnapshot<T: Sendable>(_ body: @Sendable (isolated SQLiteDatabase) throws -> T) throws -> T {
        try Task.checkCancellation()
        try executeScript("BEGIN DEFERRED;")
        do {
            let result = try body(self)
            try Task.checkCancellation()
            try executeScript("COMMIT;")
            return result
        } catch {
            try? executeScript("ROLLBACK;")
            throw error
        }
    }

    /// Only the atomic publication step may hold the Forget generation lock.
    public func publishExport(_ temporary: URL, at destination: URL, generation: UUID) throws {
        try epoch.withLockUnchecked { current in
            try Task.checkCancellation()
            guard current == generation else { throw CancellationError() }
            guard rename(temporary.path, destination.path) == 0 else {
                throw AppError(code: .storageFailed, userMessage: "Could not save the memory export.")
            }
        }
    }

    public func scan(_ sql: String, bindings: [SQLiteValue] = [],
                     _ visit: ([String: SQLiteValue]) throws -> Void) throws {
        try Self.scanStatic(sql, bindings: bindings, on: try requireDB(), visit)
    }

    private static func scanStatic(_ sql: String, bindings: [SQLiteValue], on handle: OpaquePointer,
                                   _ visit: ([String: SQLiteValue]) throws -> Void) throws {
        let stmt = try prepareStatic(sql, on: handle)
        defer { sqlite3_finalize(stmt) }
        try bindStatic(bindings, to: stmt, on: handle)

        let columnCount = Int(sqlite3_column_count(stmt))
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw AppError(code: .storageFailed, userMessage: "Database query failed.", technicalDetail: lastError(handle))
            }
            var row: [String: SQLiteValue] = [:]
            row.reserveCapacity(columnCount)
            for idx in 0..<columnCount {
                let name = String(cString: sqlite3_column_name(stmt, Int32(idx)))
                let colType = sqlite3_column_type(stmt, Int32(idx))
                switch colType {
                case SQLITE_NULL:
                    row[name] = .null
                case SQLITE_INTEGER:
                    row[name] = .int(sqlite3_column_int64(stmt, Int32(idx)))
                case SQLITE_FLOAT:
                    row[name] = .double(sqlite3_column_double(stmt, Int32(idx)))
                case SQLITE_TEXT:
                    if let cstr = sqlite3_column_text(stmt, Int32(idx)) {
                        let bytes = UnsafeBufferPointer(start: cstr, count: Int(sqlite3_column_bytes(stmt, Int32(idx))))
                        guard let value = String(bytes: bytes, encoding: .utf8) else {
                            throw AppError(code: .storageFailed, userMessage: "A stored field contains invalid text.")
                        }
                        row[name] = .text(value)
                    } else {
                        row[name] = .text("")
                    }
                case SQLITE_BLOB:
                    let len = Int(sqlite3_column_bytes(stmt, Int32(idx)))
                    if len > 0, let ptr = sqlite3_column_blob(stmt, Int32(idx)) {
                        row[name] = .blob(Data(bytes: ptr, count: len))
                    } else {
                        row[name] = .blob(Data())
                    }
                default:
                    row[name] = .null
                }
            }
            try visit(row)
        }
    }

    private static func prepareStatic(_ sql: String, on handle: OpaquePointer) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw AppError(code: .storageFailed, userMessage: "Database statement prepare failed.", technicalDetail: lastError(handle))
        }
        return stmt
    }

    private static func bindStatic(_ values: [SQLiteValue], to stmt: OpaquePointer, on handle: OpaquePointer) throws {
        for (i, value) in values.enumerated() {
            let idx = Int32(i + 1)
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(stmt, idx)
            case .int(let v):
                rc = sqlite3_bind_int64(stmt, idx, v)
            case .double(let v):
                rc = sqlite3_bind_double(stmt, idx, v)
            case .text(let s):
                rc = sqlite3_bind_text(stmt, idx, s, Int32(clamping: s.utf8.count), sqliteTransient)
            case .blob(let d):
                rc = d.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, idx, raw.baseAddress, Int32(raw.count), sqliteTransient)
                }
            }
            guard rc == SQLITE_OK else {
                throw AppError(code: .storageFailed, userMessage: "Database bind failed.", technicalDetail: lastError(handle))
            }
        }
    }

    // MARK: - Unified v2 Migrations (C2)

    private static func migrate(on handle: OpaquePointer) throws {
        try executeScriptStatic("""
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version INTEGER PRIMARY KEY,
                name TEXT NOT NULL,
                applied_at REAL NOT NULL
            );
        """, on: handle)
        let appliedRows = try queryStatic("SELECT version FROM schema_migrations;", bindings: [], on: handle)
        let applied = Set(appliedRows.compactMap { row -> Int64? in
            if case .int(let v) = row["version"] { return v }
            return nil
        })

        let migrations: [(Int64, String, String)] = [
            (1, "v2_unified_initial", Self.v1InitialDDL),
            (2, "turn_origin_and_recall_scope", """
                ALTER TABLE turns ADD COLUMN origin TEXT NOT NULL DEFAULT 'unknown'
                    CHECK(origin IN ('unknown','local','remote'));
                ALTER TABLE turns ADD COLUMN recall_scope TEXT;
                CREATE INDEX idx_turns_scope ON turns(conversation_id, recall_scope, created_at);
                CREATE TABLE IF NOT EXISTS memory_embeddings (
                    item_type TEXT NOT NULL CHECK(item_type IN ('turn','fact','doc_chunk')),
                    item_id TEXT NOT NULL, screen_free INTEGER NOT NULL CHECK(screen_free IN (0,1)),
                    model_id TEXT NOT NULL, dim INTEGER NOT NULL, vector BLOB NOT NULL, created_at REAL NOT NULL,
                    PRIMARY KEY(item_type, item_id, model_id)
                );
                """),
            (3, "document_chunk_offsets", """
                ALTER TABLE doc_chunks ADD COLUMN start_offset INTEGER;
                ALTER TABLE doc_chunks ADD COLUMN end_offset INTEGER;
                CREATE INDEX idx_documents_path ON documents(path);
                """)
        ]

        guard applied.isSubset(of: Set(migrations.map { $0.0 })) else {
            throw AppError(code: .storageFailed, userMessage: "This database needs a newer version of Rot.")
        }
        for (version, name, ddl) in migrations where !applied.contains(version) {
            try executeScriptStatic("BEGIN IMMEDIATE TRANSACTION;", on: handle)
            do {
                try executeScriptStatic(ddl, on: handle)
                try executeStatic(
                    "INSERT INTO schema_migrations (version, name, applied_at) VALUES (?, ?, ?);",
                    bindings: [.int(version), .text(name), .double(Date().timeIntervalSince1970)],
                    on: handle
                )
                try executeScriptStatic("COMMIT;", on: handle)
            } catch {
                try? executeScriptStatic("ROLLBACK;", on: handle)
                throw error
            }
        }
    }

    public static let v1InitialDDL = """
        CREATE TABLE IF NOT EXISTS conversations (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            screen_free INTEGER NOT NULL DEFAULT 1 CHECK (screen_free IN (0, 1)),
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS turns (
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
            role TEXT NOT NULL,
            title TEXT NOT NULL DEFAULT '',
            content TEXT NOT NULL,
            screen_free INTEGER NOT NULL DEFAULT 1 CHECK (screen_free IN (0, 1)),
            screen_context_mode TEXT NOT NULL CHECK (screen_context_mode IN ('current', 'cached', 'off')),
            source TEXT NOT NULL DEFAULT 'local',
            model_id TEXT,
            tokens_in INTEGER NOT NULL DEFAULT 0,
            tokens_out INTEGER NOT NULL DEFAULT 0,
            cost_usd REAL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_turns_conv_time ON turns(conversation_id, created_at);
        CREATE INDEX IF NOT EXISTS idx_turns_screen_free ON turns(screen_free, created_at);

        CREATE VIRTUAL TABLE IF NOT EXISTS turns_fts USING fts5(
            title,
            content,
            content='turns',
            content_rowid='rowid'
        );

        CREATE TRIGGER IF NOT EXISTS trg_turns_ai AFTER INSERT ON turns BEGIN
            INSERT INTO turns_fts(rowid, title, content) VALUES (new.rowid, new.title, new.content);
        END;
        CREATE TRIGGER IF NOT EXISTS trg_turns_ad AFTER DELETE ON turns BEGIN
            INSERT INTO turns_fts(turns_fts, rowid, title, content) VALUES ('delete', old.rowid, old.title, old.content);
        END;
        CREATE TRIGGER IF NOT EXISTS trg_turns_au AFTER UPDATE ON turns BEGIN
            INSERT INTO turns_fts(turns_fts, rowid, title, content) VALUES ('delete', old.rowid, old.title, old.content);
            INSERT INTO turns_fts(rowid, title, content) VALUES (new.rowid, new.title, new.content);
        END;

        CREATE TABLE IF NOT EXISTS pinned_prefs (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS entities (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            canonical_name TEXT NOT NULL,
            metadata_json TEXT NOT NULL DEFAULT '{}',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS facts (
            id TEXT PRIMARY KEY,
            entity_id TEXT REFERENCES entities(id) ON DELETE SET NULL,
            subject TEXT NOT NULL,
            predicate TEXT NOT NULL,
            object_text TEXT NOT NULL,
            confidence REAL NOT NULL DEFAULT 1.0,
            decay_score REAL NOT NULL DEFAULT 1.0,
            screen_free INTEGER NOT NULL DEFAULT 1 CHECK (screen_free IN (0, 1)),
            source_turn_id TEXT REFERENCES turns(id) ON DELETE SET NULL,
            valid_from REAL NOT NULL,
            valid_until REAL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_facts_screen_free ON facts(screen_free, valid_until);

        CREATE TABLE IF NOT EXISTS documents (
            id TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            mime_type TEXT NOT NULL,
            byte_size INTEGER NOT NULL,
            indexed_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS doc_chunks (
            id TEXT PRIMARY KEY,
            document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
            chunk_index INTEGER NOT NULL,
            page_number INTEGER,
            content TEXT NOT NULL,
            token_estimate INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_doc_chunks_doc ON doc_chunks(document_id, chunk_index);

        CREATE TABLE IF NOT EXISTS privacy_blocklist (
            id TEXT PRIMARY KEY,
            bundle_id TEXT,
            domain_pattern TEXT,
            reason TEXT NOT NULL,
            enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
            created_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS schedules (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            prompt TEXT NOT NULL,
            skill TEXT,
            cron_expr TEXT,
            timezone TEXT NOT NULL DEFAULT 'UTC',
            trigger_json TEXT NOT NULL DEFAULT '{}',
            quiet_hours_json TEXT NOT NULL DEFAULT '{}',
            misfire_policy TEXT NOT NULL DEFAULT 'skip',
            allow_cloud INTEGER NOT NULL DEFAULT 0 CHECK (allow_cloud IN (0, 1)),
            max_risk_tier INTEGER NOT NULL DEFAULT 0 CHECK (max_risk_tier BETWEEN 0 AND 3),
            max_cost_usd REAL,
            document_ids_json TEXT NOT NULL DEFAULT '[]',
            enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
            next_run_at REAL,
            last_run_at REAL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS job_runs (
            id TEXT PRIMARY KEY,
            schedule_id TEXT REFERENCES schedules(id) ON DELETE SET NULL,
            session_id TEXT NOT NULL,
            kind TEXT NOT NULL,
            state TEXT NOT NULL CHECK (state IN ('queued','running','paused_confirm','paused_user','succeeded','failed','cancelled','skipped')),
            prompt TEXT NOT NULL,
            screen_free INTEGER NOT NULL DEFAULT 1 CHECK (screen_free IN (0, 1)),
            allow_cloud INTEGER NOT NULL DEFAULT 0 CHECK (allow_cloud IN (0, 1)),
            max_risk_tier INTEGER NOT NULL DEFAULT 0 CHECK (max_risk_tier BETWEEN 0 AND 3),
            result_summary TEXT,
            error_code TEXT,
            error_message TEXT,
            cost_usd REAL,
            started_at REAL,
            finished_at REAL,
            heartbeat_at REAL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_job_runs_state ON job_runs(state, created_at);

        CREATE TABLE IF NOT EXISTS job_events (
            id TEXT PRIMARY KEY,
            job_run_id TEXT NOT NULL REFERENCES job_runs(id) ON DELETE CASCADE,
            seq INTEGER NOT NULL,
            event_type TEXT NOT NULL,
            risk_tier INTEGER NOT NULL DEFAULT 0 CHECK (risk_tier BETWEEN 0 AND 3),
            payload_json TEXT NOT NULL DEFAULT '{}',
            created_at REAL NOT NULL,
            UNIQUE(job_run_id, seq)
        );

        CREATE TABLE IF NOT EXISTS mcp_servers (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            transport TEXT NOT NULL CHECK (transport IN ('stdio', 'streamable_http')),
            command_or_url TEXT NOT NULL,
            args_json TEXT NOT NULL DEFAULT '[]',
            enabled INTEGER NOT NULL DEFAULT 0 CHECK (enabled IN (0, 1)),
            default_risk_tier INTEGER NOT NULL DEFAULT 1 CHECK (default_risk_tier BETWEEN 0 AND 3),
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS audit_log (
            id TEXT PRIMARY KEY,
            category TEXT NOT NULL,
            action TEXT NOT NULL,
            risk_tier INTEGER,
            outcome TEXT NOT NULL,
            detail_redacted TEXT,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_audit_log_time ON audit_log(created_at);
    """

    // MARK: - Memory & Screen-Free Isolation

    public func upsertConversation(id: String, title: String, screenFree: Bool, now: Double = Date().timeIntervalSince1970) throws {
        try execute(
            """
            INSERT INTO conversations (id, title, screen_free, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                screen_free = CASE WHEN conversations.screen_free = 0 OR excluded.screen_free = 0 THEN 0 ELSE 1 END,
                updated_at = excluded.updated_at;
            """,
            bindings: [.text(id), .text(title), .int(screenFree ? 1 : 0), .double(now), .double(now)]
        )
    }

    public func insertTurn(
        id: String = UUID().uuidString.lowercased(),
        conversationId: String,
        role: String,
        title: String = "",
        content: String,
        screenContext: ScreenContextMode,
        source: String = "local",
        modelId: String? = nil,
        createdAt: Double = Date().timeIntervalSince1970
    ) throws {
        let isScreenFree = (screenContext == .off)
        try upsertConversation(id: conversationId, title: title, screenFree: isScreenFree, now: createdAt)
        try execute(
            """
            INSERT INTO turns (id, conversation_id, role, title, content, screen_free, screen_context_mode, source, model_id, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(id),
                .text(conversationId),
                .text(role),
                .text(title),
                .text(content),
                .int(isScreenFree ? 1 : 0),
                .text(screenContext.rawValue),
                .text(source),
                modelId.map(SQLiteValue.text) ?? .null,
                .double(createdAt)
            ]
        )
    }

    /// FTS5 search strictly isolating `screen_free = 0` rows when `screenFreeOnly` is true.
    public func searchTurnsFTS(query ftsQuery: String, screenFreeOnly: Bool, limit: Int = 20,
                               conversationId: String? = nil, unscopedOnly: Bool = false) throws -> [StoredTurn] {
        let rows = try query("""
            SELECT t.id, t.conversation_id, t.role, t.title, t.content, t.screen_free,
                   t.screen_context_mode, t.source, t.model_id, t.created_at
            FROM turns_fts f JOIN turns t ON t.rowid = f.rowid
            WHERE turns_fts MATCH ?1 AND (?2=0 OR t.screen_free=1)
              AND (?3 IS NULL OR t.conversation_id=?3)
              AND (?4=0 OR t.recall_scope IS NULL)
            ORDER BY bm25(turns_fts), t.id LIMIT ?5
            """, bindings: [.text(ftsQuery), .int(screenFreeOnly ? 1 : 0), conversationId.map(SQLiteValue.text) ?? .null,
                            .int(unscopedOnly ? 1 : 0), .int(Int64(max(1, limit)))])
        return rows.compactMap(decodeTurn)
    }

    @discardableResult
    public func forgetSince(timestamp: Double, generation: UUID? = nil) throws -> Int {
        let current = generation ?? invalidateMemoryWrites()
        return try memoryTransaction(generation: current) { db in
            let cutoff: [SQLiteValue] = [.double(timestamp)]
            let removedFacts = "SELECT id FROM facts WHERE created_at >= ?1 OR source_turn_id IN (SELECT id FROM turns WHERE created_at >= ?1)"
            try db.execute("""
                DELETE FROM memory_embeddings WHERE
                    (item_type='turn' AND (created_at >= ?1 OR item_id IN (SELECT id FROM turns WHERE created_at >= ?1)))
                    OR (item_type='fact' AND (created_at >= ?1 OR item_id IN (\(removedFacts))));
                """, bindings: cutoff)
            try db.execute("DELETE FROM facts WHERE id IN (\(removedFacts));", bindings: cutoff)
            guard case .int(let facts)? = try db.query("SELECT changes() AS n").first?["n"] else {
                throw AppError(code: .storageFailed, userMessage: "Could not verify deleted facts.")
            }
            try db.execute("""
                DELETE FROM entities WHERE updated_at >= ?1
                    AND NOT EXISTS (SELECT 1 FROM facts WHERE entity_id = entities.id);
                """, bindings: cutoff)
            // Rebuild affected parents only. Unrelated manually named conversations stay intact.
            try db.execute("""
                UPDATE conversations SET
                    title = COALESCE((SELECT title FROM turns WHERE conversation_id=conversations.id AND created_at < ?1
                        ORDER BY created_at DESC, rowid DESC LIMIT 1),''),
                    screen_free = COALESCE((SELECT MIN(screen_free) FROM turns WHERE conversation_id=conversations.id AND created_at < ?1),1),
                    updated_at = COALESCE((SELECT MAX(created_at) FROM turns WHERE conversation_id=conversations.id AND created_at < ?1),created_at),
                    created_at = COALESCE((SELECT MIN(created_at) FROM turns WHERE conversation_id=conversations.id AND created_at < ?1),created_at)
                WHERE id IN (SELECT conversation_id FROM turns WHERE created_at >= ?1);
                """, bindings: cutoff)
            try db.execute("DELETE FROM turns WHERE created_at >= ?;", bindings: cutoff)
            guard case .int(let turns)? = try db.query("SELECT changes() AS n").first?["n"] else {
                throw AppError(code: .storageFailed, userMessage: "Could not verify deleted turns.")
            }
            try db.execute("DELETE FROM conversations WHERE NOT EXISTS (SELECT 1 FROM turns WHERE conversation_id=conversations.id)")
            try db.execute("INSERT INTO turns_fts(turns_fts, rank) VALUES ('integrity-check', 1)")
            try db.execute("""
                INSERT INTO audit_log (id, category, action, outcome, detail_redacted, created_at)
                VALUES (?, 'privacy', 'forget_since', 'ok', ?, ?)
                """, bindings: [.text(UUID().uuidString), .text("turns=\(turns) facts=\(facts)"), .double(Date().timeIntervalSince1970)])
            return Int(facts + turns)
        }
    }

    // MARK: - Unified Job State Machine (C2)

    public func enqueueJobRun(
        id: String = UUID().uuidString.lowercased(),
        scheduleId: String? = nil,
        sessionId: String,
        kind: String,
        prompt: String,
        screenFree: Bool = true,
        allowCloud: Bool = false,
        maxRiskTier: RiskTier = .t0Read,
        now: Double = Date().timeIntervalSince1970
    ) throws -> JobRunRecord {
        // Hard policy: unattended scheduled jobs cannot silently exceed T0 or exfiltrate screens.
        let safeAllowCloud = scheduleId != nil ? false : allowCloud
        let safeMaxRisk: RiskTier = scheduleId != nil ? .t0Read : maxRiskTier
        try execute(
            """
            INSERT INTO job_runs (id, schedule_id, session_id, kind, state, prompt, screen_free, allow_cloud, max_risk_tier, created_at)
            VALUES (?, ?, ?, ?, 'queued', ?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(id),
                scheduleId.map(SQLiteValue.text) ?? .null,
                .text(sessionId),
                .text(kind),
                .text(prompt),
                .int(screenFree ? 1 : 0),
                .int(safeAllowCloud ? 1 : 0),
                .int(Int64(safeMaxRisk.rawValue)),
                .double(now)
            ]
        )
        return JobRunRecord(
            id: id,
            scheduleId: scheduleId,
            sessionId: sessionId,
            kind: kind,
            state: .queued,
            prompt: prompt,
            screenFree: screenFree,
            allowCloud: safeAllowCloud,
            maxRiskTier: safeMaxRisk,
            resultSummary: nil,
            errorCode: nil,
            errorMessage: nil,
            createdAt: now
        )
    }

    public func transitionJobRun(
        id: String,
        to next: JobState,
        resultSummary: String? = nil,
        error: AppError? = nil,
        now: Double = Date().timeIntervalSince1970
    ) throws {
        let rows = try query("SELECT state FROM job_runs WHERE id = ?;", bindings: [.text(id)])
        guard let row = rows.first, case .text(let rawState) = row["state"], let current = JobState(rawValue: rawState) else {
            throw AppError(code: .invalidInput, userMessage: "Job run not found.", technicalDetail: "job_id=\(id)")
        }
        guard current.canTransition(to: next) else {
            throw AppError(
                code: .invalidInput,
                userMessage: "Invalid job state transition.",
                technicalDetail: "\(current.rawValue) -> \(next.rawValue)"
            )
        }
        let startedExpr = (next == .running) ? now : nil
        let finishedExpr = next.isTerminal ? now : nil
        try execute(
            """
            UPDATE job_runs
            SET state = ?,
                result_summary = COALESCE(?, result_summary),
                error_code = COALESCE(?, error_code),
                error_message = COALESCE(?, error_message),
                started_at = COALESCE(started_at, ?),
                finished_at = COALESCE(?, finished_at),
                heartbeat_at = ?
            WHERE id = ?;
            """,
            bindings: [
                .text(next.rawValue),
                resultSummary.map(SQLiteValue.text) ?? .null,
                error.map { .text($0.code.rawValue) } ?? .null,
                error.map { .text($0.userMessage) } ?? .null,
                startedExpr.map(SQLiteValue.double) ?? .null,
                finishedExpr.map(SQLiteValue.double) ?? .null,
                .double(now),
                .text(id)
            ]
        )
    }

    public func appendJobEvent(
        jobRunId: String,
        eventType: String,
        riskTier: RiskTier = .t0Read,
        payloadJSON: String = "{}",
        now: Double = Date().timeIntervalSince1970
    ) throws -> JobEventRecord {
        let seqRows = try query("SELECT COALESCE(MAX(seq), 0) + 1 AS next_seq FROM job_events WHERE job_run_id = ?;", bindings: [.text(jobRunId)])
        let seq: Int64
        if let row = seqRows.first, case .int(let s) = row["next_seq"] { seq = s } else { seq = 1 }
        let id = UUID().uuidString.lowercased()
        try execute(
            """
            INSERT INTO job_events (id, job_run_id, seq, event_type, risk_tier, payload_json, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(id),
                .text(jobRunId),
                .int(seq),
                .text(eventType),
                .int(Int64(riskTier.rawValue)),
                .text(payloadJSON),
                .double(now)
            ]
        )
        return JobEventRecord(id: id, jobRunId: jobRunId, seq: seq, eventType: eventType, riskTier: riskTier, payloadJSON: payloadJSON, createdAt: now)
    }

    public func fetchJobRun(id: String) throws -> JobRunRecord? {
        let rows = try query(
            "SELECT id, schedule_id, session_id, kind, state, prompt, screen_free, allow_cloud, max_risk_tier, result_summary, error_code, error_message, created_at FROM job_runs WHERE id = ?;",
            bindings: [.text(id)]
        )
        return rows.first.flatMap(decodeJobRun)
    }

    public func exportAllJSON() throws -> Data {
        let turns = try query("SELECT id, conversation_id, role, title, content, screen_free, screen_context_mode, source, model_id, created_at FROM turns ORDER BY created_at;")
            .compactMap(decodeTurn)
        let runs = try query("SELECT id, schedule_id, session_id, kind, state, prompt, screen_free, allow_cloud, max_risk_tier, result_summary, error_code, error_message, created_at FROM job_runs ORDER BY created_at;")
            .compactMap(decodeJobRun)
        struct ExportSnapshot: Codable {
            let exportedAt: Double
            let turns: [StoredTurn]
            let jobRuns: [JobRunRecord]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(ExportSnapshot(exportedAt: Date().timeIntervalSince1970, turns: turns, jobRuns: runs))
    }

    private func decodeTurn(_ row: [String: SQLiteValue]) -> StoredTurn? {
        guard case .text(let id) = row["id"],
              case .text(let conv) = row["conversation_id"],
              case .text(let role) = row["role"],
              case .text(let title) = row["title"],
              case .text(let content) = row["content"],
              case .int(let sf) = row["screen_free"],
              case .text(let modeRaw) = row["screen_context_mode"],
              let mode = ScreenContextMode(rawValue: modeRaw),
              case .text(let source) = row["source"],
              case .double(let createdAt) = row["created_at"] else {
            return nil
        }
        let modelId: String?
        if case .text(let m) = row["model_id"] { modelId = m } else { modelId = nil }
        return StoredTurn(
            id: id,
            conversationId: conv,
            role: role,
            title: title,
            content: content,
            screenFree: sf == 1,
            screenContextMode: mode,
            source: source,
            modelId: modelId,
            createdAt: createdAt
        )
    }

    private func decodeJobRun(_ row: [String: SQLiteValue]) -> JobRunRecord? {
        guard case .text(let id) = row["id"],
              case .text(let sessionId) = row["session_id"],
              case .text(let kind) = row["kind"],
              case .text(let stateRaw) = row["state"],
              let state = JobState(rawValue: stateRaw),
              case .text(let prompt) = row["prompt"],
              case .int(let sf) = row["screen_free"],
              case .int(let ac) = row["allow_cloud"],
              case .int(let mr) = row["max_risk_tier"],
              let tier = RiskTier(rawValue: Int(mr)),
              case .double(let createdAt) = row["created_at"] else {
            return nil
        }
        let sched: String? = { if case .text(let s) = row["schedule_id"] { return s } else { return nil } }()
        let res: String? = { if case .text(let s) = row["result_summary"] { return s } else { return nil } }()
        let eCode: String? = { if case .text(let s) = row["error_code"] { return s } else { return nil } }()
        let eMsg: String? = { if case .text(let s) = row["error_message"] { return s } else { return nil } }()
        return JobRunRecord(
            id: id,
            scheduleId: sched,
            sessionId: sessionId,
            kind: kind,
            state: state,
            prompt: prompt,
            screenFree: sf == 1,
            allowCloud: ac == 1,
            maxRiskTier: tier,
            resultSummary: res,
            errorCode: eCode,
            errorMessage: eMsg,
            createdAt: createdAt
        )
    }
}
