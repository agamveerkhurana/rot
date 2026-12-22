import RotCore
import RotPlatform
import Foundation
import Darwin
import SQLite3

public struct MemoryTurnRecord: Codable, Equatable, Sendable, Identifiable {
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

    public init(
        id: String,
        conversationId: String,
        role: String,
        title: String,
        content: String,
        screenFree: Bool,
        screenContextMode: ScreenContextMode,
        source: String,
        modelId: String?,
        createdAt: Double
    ) {
        self.id = id
        self.conversationId = conversationId
        self.role = role
        self.title = title
        self.content = content
        self.screenFree = screenFree
        self.screenContextMode = screenContextMode
        self.source = source
        self.modelId = modelId
        self.createdAt = createdAt
    }
}

public struct ConversationRecord: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let screenFree: Bool
    public let createdAt: Double
    public let updatedAt: Double

    public init(id: String, title: String, screenFree: Bool, createdAt: Double, updatedAt: Double) {
        self.id = id
        self.title = title
        self.screenFree = screenFree
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct PinnedPrefRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: String { key }
    public let key: String
    public let value: String
    public let updatedAt: Double

    public init(key: String, value: String, updatedAt: Double) {
        self.key = key
        self.value = value
        self.updatedAt = updatedAt
    }
}

public struct EntityRecord: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let canonicalName: String
    public let metadataJSON: String
    public let createdAt: Double
    public let updatedAt: Double
}

public struct FactRecord: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let entityId: String?
    public let subject: String
    public let predicate: String
    public let objectText: String
    public let confidence: Double
    public let decayScore: Double
    public let screenFree: Bool
    public let sourceTurnId: String?
    public let validFrom: Double
    public let validUntil: Double?
    public let createdAt: Double
    public let pinned: Bool
    public let halfLifeDays: Double
}

public struct BlocklistEntry: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let bundleId: String?
    public let domainPattern: String?
    public let reason: String
    public let enabled: Bool
    public let createdAt: Double
}

public enum MemoryItemKind: String, Codable, Sendable {
    case turn
    case fact
    case docChunk = "doc_chunk"
}

public struct RecalledMemory: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let kind: MemoryItemKind
    public let conversationId: String?
    public let text: String
    public let score: Double
    public let screenFree: Bool
    public let createdAt: Double
    public let source: String
}

public struct LegacyMigrationReport: Codable, Equatable, Sendable {
    public let conversationsImported: Int
    public let turnsImported: Int
    public let legacyScreenFreeFalseCount: Int
    public let skippedMalformed: Int
}

/// Full local-first Memory store backed by `RotPlatform.SQLiteDatabase` (WAL + FTS5 + optional vectors).
/// Enforces strict `screen_free` isolation across turns, facts, embeddings, and cross-session recall.
public actor MemoryStore {
    public nonisolated let database: SQLiteDatabase
    public let embedder: any EmbeddingProviding
    private var schemaReady = false

    public static let defaultBlockedApps: [(bundleId: String, reason: String)] = [
        ("com.1password.1password", "Password manager"),
        ("com.agilebits.onepassword7", "Password manager"),
        ("com.bitwarden.desktop", "Password manager"),
        ("com.apple.keychainaccess", "Keychain Access"),
        ("com.apple.Passwords", "Apple Passwords"),
        ("com.apple.SecurityAgent", "macOS authentication prompt"),
        ("com.apple.CoreServicesUIAgent", "System authorization dialog")
    ]

    public static let defaultBlockedDomains: [(pattern: String, reason: String)] = [
        ("*.chase.com", "Banking"),
        ("*.bankofamerica.com", "Banking"),
        ("*.wellsfargo.com", "Banking"),
        ("*.citibank.com", "Banking"),
        ("*.capitalone.com", "Banking"),
        ("*.schwab.com", "Financial institution"),
        ("*.fidelity.com", "Financial institution"),
        ("*.vanguard.com", "Financial institution"),
        ("*.stripe.com/dashboard", "Payment dashboard"),
        ("*.paypal.com", "Payment provider"),
        ("*.1password.com", "Password manager web vault"),
        ("vault.bitwarden.com", "Password manager web vault")
    ]

    public init(database: SQLiteDatabase, embedder: any EmbeddingProviding = AppleContextualEmbeddingProvider()) {
        self.database = database
        self.embedder = embedder
    }

    public func ensureSchema() async throws {
        guard !schemaReady else { return }
        try await database.executeScript("""
            CREATE TABLE IF NOT EXISTS memory_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_mem_emb_sf ON memory_embeddings(screen_free, model_id);

            CREATE TABLE IF NOT EXISTS fact_flags (
                fact_id TEXT PRIMARY KEY REFERENCES facts(id) ON DELETE CASCADE,
                pinned INTEGER NOT NULL DEFAULT 0 CHECK (pinned IN (0, 1)),
                half_life_days REAL NOT NULL DEFAULT 30.0
            );
        """)
        try await seedDefaultBlocklistIfNeeded()
        schemaReady = true
    }

    private func seedDefaultBlocklistIfNeeded() async throws {
        let existing = try await database.query("SELECT COUNT(*) AS cnt FROM privacy_blocklist;")
        if case .int(let cnt)? = existing.first?["cnt"], cnt > 0 {
            return
        }
        let now = Date().timeIntervalSince1970
        // Older versions also added System Settings, which stopped Rot from showing where a setting is.
        for bundle in ScreenSource.lookOnlyBundles {
            try await database.execute("DELETE FROM privacy_blocklist WHERE id = ?;", bindings: [.text("default-app-\(bundle)")])
        }
        for (bundle, reason) in Self.defaultBlockedApps {
            let id = "default-app-\(bundle)"
            try await database.execute(
                """
                INSERT OR IGNORE INTO privacy_blocklist (id, bundle_id, domain_pattern, reason, enabled, created_at)
                VALUES (?, ?, NULL, ?, 1, ?);
                """,
                bindings: [.text(id), .text(bundle.lowercased()), .text(reason), .double(now)]
            )
        }
        for (domain, reason) in Self.defaultBlockedDomains {
            let id = "default-dom-\(domain)"
            try await database.execute(
                """
                INSERT OR IGNORE INTO privacy_blocklist (id, bundle_id, domain_pattern, reason, enabled, created_at)
                VALUES (?, NULL, ?, ?, 1, ?);
                """,
                bindings: [.text(id), .text(domain.lowercased()), .text(reason), .double(now)]
            )
        }
    }

    // MARK: - Pause / Privacy Controls

    public func pauseMemory(until date: Date) async throws {
        try await ensureSchema()
        try await database.execute(
            "INSERT INTO memory_meta (key, value) VALUES ('paused_until', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
            bindings: [.text(String(date.timeIntervalSince1970))]
        )
        try await logAudit(category: "privacy", action: "pause_memory", outcome: "ok", detail: "until=\(Int(date.timeIntervalSince1970))")
    }

    public func resumeMemory() async throws {
        try await ensureSchema()
        try await database.execute("DELETE FROM memory_meta WHERE key = 'paused_until';")
        try await logAudit(category: "privacy", action: "resume_memory", outcome: "ok", detail: nil)
    }

    public func isMemoryPaused(now: Date = Date()) async throws -> Bool {
        try await ensureSchema()
        let rows = try await database.query("SELECT value FROM memory_meta WHERE key = 'paused_until';")
        guard case .text(let raw)? = rows.first?["value"], let ts = Double(raw) else { return false }
        return now.timeIntervalSince1970 < ts
    }

    /// Hard-deletes turns, facts, embeddings, and orphaned records created at or after `date`.
    /// Logs counts only (never deleted user content) and checkpoints WAL.
    @discardableResult
    public func forgetSince(_ date: Date, generation: UUID? = nil) async throws -> Int {
        let epoch = generation ?? database.invalidateMemoryWrites()
        try await ensureSchema()
        return try await database.forgetSince(timestamp: date.timeIntervalSince1970, generation: epoch)
    }

    public func logAudit(category: String, action: String, riskTier: RiskTier? = nil, outcome: String, detail: String?) async throws {
        try await ensureSchema()
        let safeDetail = detail.map { SecretRedactor.redact($0).text }
        try await database.execute(
            """
            INSERT INTO audit_log (id, category, action, risk_tier, outcome, detail_redacted, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(UUID().uuidString.lowercased()),
                .text(category),
                .text(action),
                riskTier.map { .int(Int64($0.rawValue)) } ?? .null,
                .text(outcome),
                safeDetail.map(SQLiteValue.text) ?? .null,
                .double(Date().timeIntervalSince1970)
            ]
        )
    }

    // MARK: - Blocklist CRUD

    public func addBlocklistEntry(bundleId: String? = nil, domainPattern: String? = nil, reason: String) async throws -> BlocklistEntry {
        try await ensureSchema()
        let cleanBundle = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanDomain = domainPattern?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (cleanBundle?.isEmpty == false) || (cleanDomain?.isEmpty == false) else {
            throw AppError(code: .invalidInput, userMessage: "Blocklist entry requires an app bundle ID or domain pattern.")
        }
        let id = UUID().uuidString.lowercased()
        let now = Date().timeIntervalSince1970
        try await database.execute(
            """
            INSERT INTO privacy_blocklist (id, bundle_id, domain_pattern, reason, enabled, created_at)
            VALUES (?, ?, ?, ?, 1, ?);
            """,
            bindings: [
                .text(id),
                cleanBundle.flatMap { $0.isEmpty ? nil : .text($0) } ?? .null,
                cleanDomain.flatMap { $0.isEmpty ? nil : .text($0) } ?? .null,
                .text(reason),
                .double(now)
            ]
        )
        return BlocklistEntry(id: id, bundleId: cleanBundle, domainPattern: cleanDomain, reason: reason, enabled: true, createdAt: now)
    }

    public func listBlocklist() async throws -> [BlocklistEntry] {
        try await ensureSchema()
        let rows = try await database.query(
            "SELECT id, bundle_id, domain_pattern, reason, enabled, created_at FROM privacy_blocklist ORDER BY created_at;"
        )
        return try rows.map(Self.decodeRule)
    }

    private static func decodeRule(_ row: Row) throws -> BlocklistEntry {
        guard case .text(let id)? = row["id"],
              case .text(let reason)? = row["reason"],
              case .int(let enabled)? = row["enabled"],
              case .double(let createdAt)? = row["created_at"], enabled == 0 || enabled == 1 else {
            throw AppError(code: .storageFailed, userMessage: "Cannot read privacy rules.")
        }
        let bundle: String? = { if case .text(let b)? = row["bundle_id"] { return b } else { return nil } }()
        let domain: String? = { if case .text(let d)? = row["domain_pattern"] { return d } else { return nil } }()
        guard bundle?.isEmpty == false || domain?.isEmpty == false else {
            throw AppError(code: .storageFailed, userMessage: "An app or domain rule is unreadable.")
        }
        return BlocklistEntry(id: id, bundleId: bundle, domainPattern: domain, reason: reason, enabled: enabled == 1, createdAt: createdAt)
    }

    public func setBlocklistEntryEnabled(id: String, enabled: Bool) async throws {
        try await ensureSchema()
        try await database.execute(
            "UPDATE privacy_blocklist SET enabled = ? WHERE id = ?;",
            bindings: [.int(enabled ? 1 : 0), .text(id)]
        )
    }

    public func removeBlocklistEntry(id: String) async throws {
        try await ensureSchema()
        try await database.execute("DELETE FROM privacy_blocklist WHERE id = ?;", bindings: [.text(id)])
    }

    public func isAppBlocked(bundleId: String) async -> Bool {
        let lower = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty, let entries = try? await listBlocklist() else { return true }
        return ScreenSource.blockedBundles.contains(lower)
            || Self.defaultBlockedApps.contains { $0.bundleId.lowercased() == lower }
            || entries.contains { $0.enabled && $0.bundleId?.lowercased() == lower }
    }

    private static let browserSchemes: Set<String> = ["about", "arc", "brave", "chrome", "edge", "favorites", "file", "opera", "vivaldi"]

    public func isURLBlocked(_ urlString: String) async -> Bool {
        guard let url = URL(string: urlString, encodingInvalidCharacters: false) else { return true }
        // A browser's own pages (new tab, history) and local files belong to no site. Its password pages stay blocked.
        if let scheme = url.scheme?.lowercased(), Self.browserSchemes.contains(scheme) {
            return ["password", "logins", "wallet", "payment", "autofill"].contains { urlString.lowercased().contains($0) }
        }
        guard ["http", "https"].contains(url.scheme?.lowercased()),
              url.user == nil, url.password == nil,
              let name = url.host(percentEncoded: false)?.lowercased(),
              let entries = try? await listBlocklist() else { return true }
        let host = name.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty, !host.contains(".."), !host.contains("\\") else { return true }
        let path = url.standardized.path(percentEncoded: false).lowercased()
        let patterns = Self.defaultBlockedDomains.map(\.pattern) + entries.filter(\.enabled).compactMap(\.domainPattern)
        return patterns.contains { pattern in
            let parts = pattern.lowercased().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            let domain = String(parts[0])
            let root = (domain.hasPrefix("*.") ? String(domain.dropFirst(2)) : domain)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !root.isEmpty, !root.contains("*") else { return true }
            guard host == root || host.hasSuffix("." + root) else { return false }
            guard parts.count == 2, !parts[1].isEmpty else { return true }
            let prefix = "/" + parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return path == prefix || path.hasPrefix(prefix + "/")
        }
    }

    // MARK: - Conversations & Untruncated Turns

    /// Commit both halves together only after a successful turn. Unknown legacy rows
    /// retain a NULL scope, so they cannot be picked up by destination-scoped recall.
    public func recordExchange(conversationId: String, question: String, answer: String,
                               screen: ScreenContextMode, local: Bool, scope: String, modelID: String,
                               generation: UUID, now: Double = Date().timeIntervalSince1970) async throws {
        try await ensureSchema()
        guard !scope.isEmpty, !question.isEmpty, !answer.isEmpty,
              try await !isMemoryPaused() else { return }
        let rows = [("user", SecretRedactor.redact(question).text), ("assistant", SecretRedactor.redact(answer).text)]
        try await database.memoryTransaction(generation: generation) { db in
            for (role, text) in rows {
                let id = UUID().uuidString
                try db.insertTurn(id: id, conversationId: conversationId, role: role, title: String(text.prefix(60)),
                    content: text, screenContext: screen, source: "chat", modelId: modelID, createdAt: now)
                try db.execute("UPDATE turns SET origin=?, recall_scope=? WHERE id=?",
                    bindings: [.text(local ? "local" : "remote"), .text(scope), .text(id)])
            }
        }
    }

    public func history(conversationId: String, scope: String, local: Bool, screen: ScreenContextMode) async throws -> String? {
        try await ensureSchema()
        guard !scope.isEmpty, try await !isMemoryPaused() else { return nil }
        let rows = try await database.query("""
            SELECT role, content FROM turns WHERE conversation_id=? AND recall_scope=? AND origin=?
              AND (?=1 OR screen_free=1) ORDER BY created_at DESC, rowid DESC LIMIT 6
            """, bindings: [.text(conversationId), .text(scope), .text(local ? "local" : "remote"), .int(screen == .off ? 0 : 1)])
        let lines = rows.reversed().compactMap { row -> String? in
            guard case .text(let role)? = row["role"], case .text(let text)? = row["content"] else { return nil }
            return "[\(role)] \(text.prefix(1000))"
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    public func recordTurn(
        id: String = UUID().uuidString.lowercased(),
        conversationId: String,
        role: String,
        title: String = "",
        content: String,
        screenContext: ScreenContextMode,
        source: String = "chat",
        modelId: String? = nil,
        createdAt: Double = Date().timeIntervalSince1970,
        skipIfPaused: Bool = true
    ) async throws -> Bool {
        let epoch = database.memoryGeneration
        try await ensureSchema()
        if skipIfPaused {
            let paused = try await isMemoryPaused(now: Date(timeIntervalSince1970: createdAt))
            if paused { return false }
        }
        let cleanContent = SecretRedactor.redact(content).text
        let cleanTitle = SecretRedactor.redact(title).text
        // Untruncated full storage!
        try await database.memoryTransaction(generation: epoch) { db in
            try db.insertTurn(
                id: id,
                conversationId: conversationId,
                role: role,
                title: cleanTitle,
                content: cleanContent,
                screenContext: screenContext,
                source: source,
                modelId: modelId,
                createdAt: createdAt
            )
        }
        let isScreenFree = (screenContext == .off)
        if let vec = await embedder.embed("\(cleanTitle)\n\(cleanContent)") {
            try await storeEmbedding(
                itemType: .turn,
                itemId: id,
                screenFree: isScreenFree,
                vector: vec,
                createdAt: createdAt, generation: epoch
            )
        }
        return true
    }

    public func listConversations(screenFreeOnly: Bool = false, limit: Int = 50) async throws -> [ConversationRecord] {
        try await ensureSchema()
        let sql = screenFreeOnly
            ? "SELECT id, title, screen_free, created_at, updated_at FROM conversations WHERE screen_free = 1 ORDER BY updated_at DESC LIMIT ?;"
            : "SELECT id, title, screen_free, created_at, updated_at FROM conversations ORDER BY updated_at DESC LIMIT ?;"
        let rows = try await database.query(sql, bindings: [.int(Int64(max(1, limit)))])
        return rows.compactMap(Self.decodeConversation)
    }

    private static func decodeConversation(_ row: Row) -> ConversationRecord? {
        guard case .text(let id)? = row["id"],
              case .text(let title)? = row["title"],
              case .int(let sf)? = row["screen_free"],
              case .double(let createdAt)? = row["created_at"],
              case .double(let updatedAt)? = row["updated_at"] else { return nil }
        return ConversationRecord(id: id, title: title, screenFree: sf == 1, createdAt: createdAt, updatedAt: updatedAt)
    }

    public func renameConversation(id: String, title: String) async throws {
        try await ensureSchema()
        try await database.execute(
            "UPDATE conversations SET title = ?, updated_at = ? WHERE id = ?;",
            bindings: [.text(title), .double(Date().timeIntervalSince1970), .text(id)]
        )
    }

    public func deleteConversation(id: String) async throws {
        try await ensureSchema()
        try await database.memoryTransaction(generation: database.memoryGeneration) { db in
            let turns = "SELECT id FROM turns WHERE conversation_id=?"
            let facts = "SELECT id FROM facts WHERE source_turn_id IN (\(turns))"
            try db.execute("DELETE FROM memory_embeddings WHERE item_type='turn' AND item_id IN (\(turns))", bindings: [.text(id)])
            try db.execute("DELETE FROM memory_embeddings WHERE item_type='fact' AND item_id IN (\(facts))", bindings: [.text(id)])
            try db.execute("DELETE FROM facts WHERE source_turn_id IN (\(turns))", bindings: [.text(id)])
            try db.execute("DELETE FROM conversations WHERE id=?", bindings: [.text(id)])
        }
        try await logAudit(category: "privacy", action: "delete_conversation", outcome: "ok", detail: "id=\(id)")
    }

    /// Returns recent turns strictly within the requested conversation.
    /// When `screenContext == .off`, returns ONLY `screen_free = 1` rows.
    public func recentTurns(conversationId: String, screenContext: ScreenContextMode, limit: Int = 6,
                            unscopedOnly: Bool = false) async throws -> [MemoryTurnRecord] {
        try await ensureSchema()
        let rows = try await database.query("""
            SELECT id, conversation_id, role, title, content, screen_free, screen_context_mode, source, model_id, created_at
            FROM turns WHERE conversation_id = ? AND (?=0 OR screen_free=1) AND (?=0 OR recall_scope IS NULL)
            ORDER BY created_at DESC, rowid DESC LIMIT ?
            """, bindings: [.text(conversationId), .int(screenContext == .off ? 1 : 0),
                            .int(unscopedOnly ? 1 : 0), .int(Int64(max(1, limit)))])
        return rows.compactMap(Self.decodeTurn).reversed()
    }

    // MARK: - Pinned Preferences

    public func setPinnedPref(key: String, value: String, now: Double = Date().timeIntervalSince1970) async throws {
        try await ensureSchema()
        let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw AppError(code: .invalidInput, userMessage: "Preference key cannot be empty.")
        }
        try await database.execute(
            """
            INSERT INTO pinned_prefs (key, value, updated_at) VALUES (?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at;
            """,
            bindings: [.text(cleanKey), .text(SecretRedactor.redact(value).text), .double(now)]
        )
    }

    public func listPinnedPrefs() async throws -> [PinnedPrefRecord] {
        try await ensureSchema()
        let rows = try await database.query("SELECT key, value, updated_at FROM pinned_prefs ORDER BY key;")
        return rows.compactMap(Self.decodePref)
    }

    private static func decodePref(_ row: Row) -> PinnedPrefRecord? {
        guard case .text(let k)? = row["key"],
              case .text(let v)? = row["value"],
              case .double(let u)? = row["updated_at"] else { return nil }
        return PinnedPrefRecord(key: k, value: v, updatedAt: u)
    }

    public func deletePinnedPref(key: String) async throws {
        try await ensureSchema()
        try await database.execute("DELETE FROM pinned_prefs WHERE key = ?;", bindings: [.text(key)])
    }

    // MARK: - Entities & Bi-Temporal Facts

    public func upsertEntity(
        id: String? = nil,
        kind: String,
        canonicalName: String,
        metadataJSON: String = "{}",
        now: Double = Date().timeIntervalSince1970
    ) async throws -> EntityRecord {
        let epoch = database.memoryGeneration
        try await ensureSchema()
        let existing = try await database.query(
            "SELECT id, created_at FROM entities WHERE kind = ? AND lower(canonical_name) = lower(?);",
            bindings: [.text(kind), .text(canonicalName)]
        )
        if let row = existing.first, case .text(let eid)? = row["id"], case .double(let created)? = row["created_at"] {
            try await database.memoryTransaction(generation: epoch) { db in
                try db.execute(
                    "UPDATE entities SET canonical_name = ?, metadata_json = ?, updated_at = ? WHERE id = ?;",
                    bindings: [.text(canonicalName), .text(metadataJSON), .double(now), .text(eid)]
                )
            }
            return EntityRecord(id: eid, kind: kind, canonicalName: canonicalName, metadataJSON: metadataJSON, createdAt: created, updatedAt: now)
        }
        let newId = id ?? UUID().uuidString.lowercased()
        try await database.memoryTransaction(generation: epoch) { db in
            try db.execute(
                """
                INSERT INTO entities (id, kind, canonical_name, metadata_json, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?);
                """,
                bindings: [.text(newId), .text(kind), .text(canonicalName), .text(metadataJSON), .double(now), .double(now)]
            )
        }
        return EntityRecord(id: newId, kind: kind, canonicalName: canonicalName, metadataJSON: metadataJSON, createdAt: now, updatedAt: now)
    }

    public func recordFact(
        id: String = UUID().uuidString.lowercased(),
        entityId: String? = nil,
        subject: String,
        predicate: String,
        objectText: String,
        confidence: Double = 0.85,
        screenFree: Bool,
        sourceTurnId: String? = nil,
        validFrom: Double = Date().timeIntervalSince1970,
        pinned: Bool = false,
        halfLifeDays: Double = 30.0
    ) async throws -> FactRecord {
        let epoch = database.memoryGeneration
        try await ensureSchema()
        let safeObject = SecretRedactor.redact(objectText).text
        let safeSubject = SecretRedactor.redact(subject).text
        let clampedConf = min(1.0, max(0.0, confidence))
        let now = Date().timeIntervalSince1970
        try await database.memoryTransaction(generation: epoch) { db in
            try db.execute(
                """
                INSERT INTO facts (id, entity_id, subject, predicate, object_text, confidence, decay_score, screen_free, source_turn_id, valid_from, valid_until, created_at)
                VALUES (?, ?, ?, ?, ?, ?, 1.0, ?, ?, ?, NULL, ?);
                """,
                bindings: [
                    .text(id),
                    entityId.map(SQLiteValue.text) ?? .null,
                    .text(safeSubject),
                    .text(predicate),
                    .text(safeObject),
                    .double(clampedConf),
                    .int(screenFree ? 1 : 0),
                    sourceTurnId.map(SQLiteValue.text) ?? .null,
                    .double(validFrom),
                    .double(now)
                ]
            )
            try db.execute(
                """
                INSERT INTO fact_flags (fact_id, pinned, half_life_days) VALUES (?, ?, ?)
                ON CONFLICT(fact_id) DO UPDATE SET pinned = excluded.pinned, half_life_days = excluded.half_life_days;
                """,
                bindings: [.text(id), .int(pinned ? 1 : 0), .double(max(1.0, halfLifeDays))]
            )
        }
        if let vec = await embedder.embed("\(safeSubject) \(predicate) \(safeObject)") {
            try await storeEmbedding(
                itemType: .fact,
                itemId: id,
                screenFree: screenFree,
                vector: vec,
                createdAt: now, generation: epoch
            )
        }
        return FactRecord(
            id: id,
            entityId: entityId,
            subject: safeSubject,
            predicate: predicate,
            objectText: safeObject,
            confidence: clampedConf,
            decayScore: 1.0,
            screenFree: screenFree,
            sourceTurnId: sourceTurnId,
            validFrom: validFrom,
            validUntil: nil,
            createdAt: now,
            pinned: pinned,
            halfLifeDays: max(1.0, halfLifeDays)
        )
    }

    public func supersedeFact(oldFactId: String, validUntil: Double = Date().timeIntervalSince1970) async throws {
        try await ensureSchema()
        try await database.memoryTransaction(generation: database.memoryGeneration) { db in
            try db.execute("UPDATE facts SET valid_until = ? WHERE id = ?;", bindings: [.double(validUntil), .text(oldFactId)])
            try db.execute("DELETE FROM memory_embeddings WHERE item_type='fact' AND item_id=?", bindings: [.text(oldFactId)])
        }
    }

    public func listActiveFacts(screenFreeOnly: Bool, limit: Int = 100) async throws -> [FactRecord] {
        try await ensureSchema()
        let sql = screenFreeOnly
            ? """
                SELECT f.id, f.entity_id, f.subject, f.predicate, f.object_text, f.confidence, f.decay_score,
                       f.screen_free, f.source_turn_id, f.valid_from, f.valid_until, f.created_at,
                       COALESCE(ff.pinned, 0) AS pinned, COALESCE(ff.half_life_days, 30.0) AS half_life_days
                FROM facts f
                LEFT JOIN fact_flags ff ON ff.fact_id = f.id
                WHERE f.valid_until IS NULL AND f.screen_free = 1
                ORDER BY pinned DESC, f.created_at DESC, f.id
                LIMIT ?;
              """
            : """
                SELECT f.id, f.entity_id, f.subject, f.predicate, f.object_text, f.confidence, f.decay_score,
                       f.screen_free, f.source_turn_id, f.valid_from, f.valid_until, f.created_at,
                       COALESCE(ff.pinned, 0) AS pinned, COALESCE(ff.half_life_days, 30.0) AS half_life_days
                FROM facts f
                LEFT JOIN fact_flags ff ON ff.fact_id = f.id
                WHERE f.valid_until IS NULL
                ORDER BY pinned DESC, f.created_at DESC, f.id
                LIMIT ?;
              """
        let rows = try await database.query(sql, bindings: [.int(Int64(max(1, limit)))])
        return rows.compactMap(Self.decodeFact)
    }

    public func deleteFact(id: String) async throws {
        try await ensureSchema()
        try await database.memoryTransaction(generation: database.memoryGeneration) { db in
            try db.execute("DELETE FROM memory_embeddings WHERE item_type='fact' AND item_id=?", bindings: [.text(id)])
            try db.execute("DELETE FROM facts WHERE id=?", bindings: [.text(id)])
        }
    }

    // MARK: - Hybrid FTS5 + Vector Reciprocal Rank Fusion Recall

    public static func decayFactor(createdAt: Double, now: Double, halfLifeDays: Double, pinned: Bool) -> Double {
        if pinned { return 1.0 }
        let ageDays = max(0.0, (now - createdAt) / 86_400.0)
        return exp(-log(2.0) * ageDays / max(1.0, halfLifeDays))
    }

    /// Sanitizes user text into an FTS5 OR query preserving short acronyms (e.g., `e1`, `d8`, `API`, `k8s`, `Pi`).
    public static func buildFTSQuery(from raw: String) -> String {
        let tokens = raw
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.count >= 2 }
        var unique: [String] = []
        var seen = Set<String>()
        for token in tokens {
            let lower = token.lowercased()
            if seen.insert(lower).inserted {
                unique.append("\"\(token)\"")
            }
            if unique.count >= 12 { break }
        }
        return unique.joined(separator: " OR ")
    }

    public func storeEmbedding(
        itemType: MemoryItemKind,
        itemId: String,
        screenFree: Bool,
        vector: [Float],
        createdAt: Double = Date().timeIntervalSince1970,
        generation: UUID? = nil
    ) async throws {
        let epoch = generation ?? database.memoryGeneration
        try await ensureSchema()
        let normalized = VectorMath.normalize(vector)
        let blob = VectorMath.encode(normalized)
        let model = embedder.modelId
        try await database.memoryTransaction(generation: epoch) { db in
            if itemType == .fact {
                guard try !db.query("SELECT 1 FROM facts WHERE id=? AND valid_until IS NULL", bindings: [.text(itemId)]).isEmpty else { return }
            } else if itemType == .turn {
                guard try !db.query("SELECT 1 FROM turns WHERE id=?", bindings: [.text(itemId)]).isEmpty else { return }
            }
            try db.execute(
                """
                INSERT INTO memory_embeddings (item_type, item_id, screen_free, model_id, dim, vector, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(item_type, item_id, model_id) DO UPDATE SET
                    vector = excluded.vector,
                    dim = excluded.dim,
                    screen_free = excluded.screen_free,
                    created_at = excluded.created_at;
                """,
                bindings: [
                    .text(itemType.rawValue),
                    .text(itemId),
                    .int(screenFree ? 1 : 0),
                    .text(model),
                    .int(Int64(normalized.count)),
                    .blob(blob),
                    .double(createdAt)
                ]
            )
        }
    }

    /// Hybrid FTS5 BM25 + optional cosine vector RRF recall with strict `screen_free` isolation.
    /// Note: when `screenContext == .off`, ONLY `screen_free = 1` rows from the SAME session
    /// are returned for turns (plus `screen_free = 1` active facts). No visual memory ever leaks.
    public func recall(
        query: String,
        conversationId: String?,
        screenContext: ScreenContextMode,
        limit: Int = 8,
        now: Double = Date().timeIntervalSince1970
    ) async throws -> [RecalledMemory] {
        try await ensureSchema()
        let generation = database.memoryGeneration
        let queryVec = await embedder.embed(query)
        let model = embedder.modelId
        return try await database.readSnapshot { db in
            let matches = try Self.rank(db, query: query, queryVec: queryVec, model: model,
                conversationId: conversationId, sfOnly: screenContext == .off, limit: limit, now: now)
            guard generation == db.memoryGeneration else { throw CancellationError() }
            return matches
        }
    }

    private static func rank(_ database: isolated SQLiteDatabase, query: String, queryVec: [Float]?, model: String,
                             conversationId: String?, sfOnly: Bool, limit: Int, now: Double) throws -> [RecalledMemory] {
        let ftsQuery = Self.buildFTSQuery(from: query)
        let requiredConv = sfOnly ? conversationId : nil
        var pinned = Set<String>()
        let k: Double = 60.0
        var rrfScores: [String: Double] = [:]
        var candidates: [String: (kind: MemoryItemKind, id: String, conv: String?, text: String, sf: Bool, createdAt: Double, source: String, decay: Double, conf: Double)] = [:]

        // 1. Lexical FTS5 BM25 over turns
        if !ftsQuery.isEmpty {
            let ftsTurns = try database.searchTurnsFTS(query: ftsQuery, screenFreeOnly: sfOnly, limit: 40,
                conversationId: requiredConv, unscopedOnly: true)
            for (rank, turn) in ftsTurns.enumerated() {
                if sfOnly, let conversationId, turn.conversationId != conversationId {
                    continue
                }
                let key = "turn:\(turn.id)"
                let decay = Self.decayFactor(createdAt: turn.createdAt, now: now, halfLifeDays: 14.0, pinned: false)
                candidates[key] = (.turn, turn.id, turn.conversationId, turn.content, turn.screenFree, turn.createdAt, turn.source, decay, 1.0)
                rrfScores[key, default: 0.0] += 1.0 / (k + Double(rank + 1))
            }
        }

        // 2. Active facts lexical match + decay
        let queryTerms = Set(query.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 })
        let eligibility: [SQLiteValue] = [.int(sfOnly ? 1 : 0), requiredConv.map(SQLiteValue.text) ?? .null, .double(now)]
        let factFilter = """
            f.valid_until IS NULL AND f.valid_from <= ?3 AND (?1=0 OR f.screen_free=1)
            AND (f.source_turn_id IS NULL OR EXISTS (
                SELECT 1 FROM turns parent WHERE parent.id=f.source_turn_id AND parent.recall_scope IS NULL
                AND (?1=0 OR parent.screen_free=1) AND (?2 IS NULL OR parent.conversation_id=?2)))
            """
        var matchedFacts: [(FactRecord, Int)] = []
        func orderFacts(_ a: (FactRecord, Int), _ b: (FactRecord, Int)) -> Bool {
            if a.0.pinned != b.0.pinned { return a.0.pinned }
            if a.1 != b.1 { return a.1 > b.1 }
            return a.0.id < b.0.id
        }
        try database.scan("""
            SELECT f.*, COALESCE(ff.pinned,0) AS pinned, COALESCE(ff.half_life_days,30.0) AS half_life_days
            FROM facts f LEFT JOIN fact_flags ff ON ff.fact_id=f.id WHERE \(factFilter)
            """, bindings: eligibility) { row in
            try Task.checkCancellation()
            guard let fact = Self.decodeFact(row) else { return }
            let haystack = "\(fact.subject) \(fact.predicate) \(fact.objectText)".lowercased()
            let hits = queryTerms.filter { haystack.contains($0) }.count
            guard hits > 0 else { return }
            matchedFacts.append((fact, hits))
            if matchedFacts.count >= 80 { matchedFacts.sort(by: orderFacts); matchedFacts.removeLast(40) }
        }
        matchedFacts.sort(by: orderFacts)

        for (rank, pair) in matchedFacts.prefix(40).enumerated() {
            let fact = pair.0
            let key = "fact:\(fact.id)"
            if fact.pinned { pinned.insert(fact.id) }
            let decay = Self.decayFactor(createdAt: fact.createdAt, now: now, halfLifeDays: fact.halfLifeDays, pinned: fact.pinned)
            let text = "\(fact.subject) \(fact.predicate): \(fact.objectText)"
            candidates[key] = (.fact, fact.id, nil, text, fact.screenFree, fact.createdAt, "fact", decay, fact.confidence)
            rrfScores[key, default: 0.0] += 1.15 / (k + Double(rank + 1))
        }

        // 3. Semantic vector KNN (partitioned strictly by screen_free in SQL!)
        if let queryVec, !queryVec.isEmpty {
            let vecSQL = """
                SELECT e.item_type,e.item_id,e.vector,e.dim FROM memory_embeddings e
                WHERE e.model_id=?4 AND e.dim=?5 AND (?1=0 OR e.screen_free=1) AND (
                    (e.item_type='turn' AND EXISTS (
                        SELECT 1 FROM turns t WHERE t.id=e.item_id AND t.recall_scope IS NULL
                        AND (?1=0 OR t.screen_free=1) AND (?2 IS NULL OR t.conversation_id=?2)))
                    OR (e.item_type='fact' AND EXISTS (
                        SELECT 1 FROM facts f WHERE f.id=e.item_id AND \(factFilter))))
                """
            typealias Hit = (String, MemoryItemKind, String, Double)
            func better(_ a: Hit, _ b: Hit) -> Bool { a.3 == b.3 ? a.0 < b.0 : a.3 > b.3 }
            var scored: [Hit] = []
            try database.scan(vecSQL, bindings: eligibility + [.text(model), .int(Int64(queryVec.count))]) { row in
                try Task.checkCancellation()
                guard case .text(let typeRaw)? = row["item_type"],
                      let kind = MemoryItemKind(rawValue: typeRaw),
                      case .text(let itemId)? = row["item_id"],
                      case .blob(let blob)? = row["vector"],
                      case .int(let dim)? = row["dim"],
                      let storedVec = VectorMath.decode(blob, expectedDim: Int(dim)) else { return }
                let sim = VectorMath.cosineSimilarity(queryVec, storedVec)
                if sim > 0.15 {
                    scored.append(("\(kind.rawValue):\(itemId)", kind, itemId, sim))
                    if scored.count >= 80 { scored.sort(by: better); scored.removeLast(40) }
                }
            }
            scored.sort(by: better)
            for (rank, hit) in scored.prefix(40).enumerated() {
                let (key, kind, itemId, _) = hit
                if candidates[key] == nil {
                    if let loaded = try Self.loadCandidate(database, kind: kind, id: itemId, sfOnly: sfOnly, requiredConv: sfOnly ? conversationId : nil, now: now) {
                        candidates[key] = loaded
                    } else {
                        continue
                    }
                }
                rrfScores[key, default: 0.0] += 1.2 / (k + Double(rank + 1))
            }
        }

        let ranked: [RecalledMemory] = rrfScores.compactMap { key, baseRRF in
            guard let item = candidates[key] else { return nil }
            let finalScore = baseRRF * (0.35 + 0.65 * item.decay) * item.conf
            return RecalledMemory(
                id: item.id,
                kind: item.kind,
                conversationId: item.conv,
                text: item.text,
                score: finalScore,
                screenFree: item.sf,
                createdAt: item.createdAt,
                source: item.source
            )
        }.sorted {
            let pa = $0.kind == .fact && pinned.contains($0.id)
            let pb = $1.kind == .fact && pinned.contains($1.id)
            if pa != pb { return pa }
            if $0.score != $1.score { return $0.score > $1.score }
            return ($0.kind.rawValue, $0.id) < ($1.kind.rawValue, $1.id)
        }

        return Array(ranked.prefix(max(1, limit)))
    }

    private static func loadCandidate(_ database: isolated SQLiteDatabase,
        kind: MemoryItemKind,
        id: String,
        sfOnly: Bool,
        requiredConv: String?,
        now: Double
    ) throws -> (kind: MemoryItemKind, id: String, conv: String?, text: String, sf: Bool, createdAt: Double, source: String, decay: Double, conf: Double)? {
        switch kind {
        case .turn:
            let sql = sfOnly
                ? "SELECT id, conversation_id, role, title, content, screen_free, screen_context_mode, source, model_id, created_at FROM turns WHERE id = ? AND screen_free = 1;"
                : "SELECT id, conversation_id, role, title, content, screen_free, screen_context_mode, source, model_id, created_at FROM turns WHERE id = ?;"
            guard let row = try database.query(sql, bindings: [.text(id)]).first,
                  let turn = Self.decodeTurn(row) else { return nil }
            if let requiredConv, turn.conversationId != requiredConv { return nil }
            let decay = Self.decayFactor(createdAt: turn.createdAt, now: now, halfLifeDays: 14.0, pinned: false)
            return (.turn, turn.id, turn.conversationId, turn.content, turn.screenFree, turn.createdAt, turn.source, decay, 1.0)
        case .fact:
            let sql = sfOnly
                ? """
                    SELECT f.id, f.entity_id, f.subject, f.predicate, f.object_text, f.confidence, f.decay_score,
                           f.screen_free, f.source_turn_id, f.valid_from, f.valid_until, f.created_at,
                           COALESCE(ff.pinned, 0) AS pinned, COALESCE(ff.half_life_days, 30.0) AS half_life_days
                    FROM facts f LEFT JOIN fact_flags ff ON ff.fact_id = f.id
                    WHERE f.id = ? AND f.valid_until IS NULL AND f.screen_free = 1;
                  """
                : """
                    SELECT f.id, f.entity_id, f.subject, f.predicate, f.object_text, f.confidence, f.decay_score,
                           f.screen_free, f.source_turn_id, f.valid_from, f.valid_until, f.created_at,
                           COALESCE(ff.pinned, 0) AS pinned, COALESCE(ff.half_life_days, 30.0) AS half_life_days
                    FROM facts f LEFT JOIN fact_flags ff ON ff.fact_id = f.id
                    WHERE f.id = ? AND f.valid_until IS NULL;
                  """
            guard let row = try database.query(sql, bindings: [.text(id)]).first,
                  let fact = Self.decodeFact(row) else { return nil }
            let decay = Self.decayFactor(createdAt: fact.createdAt, now: now, halfLifeDays: fact.halfLifeDays, pinned: fact.pinned)
            return (.fact, fact.id, nil, "\(fact.subject) \(fact.predicate): \(fact.objectText)", fact.screenFree, fact.createdAt, "fact", decay, fact.confidence)
        case .docChunk:
            return nil
        }
    }

    // MARK: - Full JSON Export

    /// Compatibility for callers that explicitly need an in-memory representation.
    public func exportAllJSON() async throws -> Data {
        let generation = database.memoryGeneration
        try await ensureSchema()
        return try await database.readSnapshot { db in
            var data = Data()
            try Self.streamExport(db, generation: generation) { data.append($0) }
            return data
        }
    }

    /// Keep the previous export intact until every category is written, verified
    /// and synced. The final rename and Forget share a generation lock.
    public func exportAllJSON(to url: URL) async throws {
        let generation = database.memoryGeneration
        try await ensureSchema()
        let destination = url.standardizedFileURL
        let path = destination.resolvingSymlinksInPath().path
        let source = URL(fileURLWithPath: await database.path).resolvingSymlinksInPath().path
        guard url.isFileURL, ![source, source + "-wal", source + "-shm", source + "-journal"].contains(path)
        else { throw Self.invalidExport }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".rot-\(UUID().uuidString).tmp")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Self.invalidExport }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? file.close()
            try? FileManager.default.removeItem(at: temporary)
        }
        try await database.readSnapshot { db in
            var buffer = Data()
            try Self.streamExport(db, generation: generation) { chunk in
                buffer.append(chunk)
                if buffer.count >= 65536 {
                    try file.write(contentsOf: buffer)
                    buffer = Data()
                }
            }
            if !buffer.isEmpty { try file.write(contentsOf: buffer) }
        }
        try file.synchronize()
        try file.close()
        try await database.publishExport(temporary, at: destination, generation: generation)
    }

    private static let invalidExport = AppError(code: .storageFailed, userMessage: "Could not verify a complete memory export.")
    private typealias Row = [String: SQLiteValue]

    private static func streamExport(_ db: isolated SQLiteDatabase, generation: UUID,
                                     write: (Data) throws -> Void) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder()
        try write(Data("{\"schemaVersion\":2,\"exportedAt\":\(Date().timeIntervalSince1970)".utf8))
        func category<T: Codable & Equatable>(_ db: isolated SQLiteDatabase, _ key: String, _ sql: String,
                                             _ decode: (Row) throws -> T?) throws {
            guard case .int(let expected)? = try db.query("SELECT count(*) AS n FROM (\(sql))").first?["n"]
            else { throw Self.invalidExport }
            try write(Data(",\"\(key)\":[".utf8))
            var count: Int64 = 0
            try db.scan(sql) { row in
                try Task.checkCancellation()
                guard generation == db.memoryGeneration else { throw CancellationError() }
                guard let value = try decode(row) else { throw Self.invalidExport }
                let encoded = try encoder.encode(value)
                guard try decoder.decode(T.self, from: encoded) == value else { throw Self.invalidExport }
                if count != 0 { try write(Data([44])) }
                try write(encoded)
                count += 1
            }
            guard count == expected else { throw Self.invalidExport }
            try write(Data([93]))
        }

        try category(db, "conversations", "SELECT * FROM conversations ORDER BY updated_at DESC,id", Self.decodeConversation)
        try category(db, "turns", "SELECT * FROM turns ORDER BY created_at,rowid", Self.decodeTurn)
        try category(db, "pinnedPreferences", "SELECT * FROM pinned_prefs ORDER BY key", Self.decodePref)
        try category(db, "activeFacts", """
            SELECT f.*,COALESCE(ff.pinned,0) AS pinned,COALESCE(ff.half_life_days,30.0) AS half_life_days
            FROM facts f LEFT JOIN fact_flags ff ON ff.fact_id=f.id
            WHERE f.valid_until IS NULL ORDER BY f.created_at DESC,f.id
            """, Self.decodeFact)
        try category(db, "blocklist", "SELECT * FROM privacy_blocklist ORDER BY created_at,id", Self.decodeRule)
        guard generation == db.memoryGeneration else { throw CancellationError() }
        try write(Data([125]))
    }

    // MARK: - Lossless Read-Only Legacy v1 Migration

    /// Reads a version 1 `memory.sqlite` strictly READ-ONLY without modifying it.
    /// Legacy rows lacking `screen_free` or with `screen_free = 0` are preserved as `screen_free = 0`!
    public func migrateLegacyV1(from legacyDBURL: URL) async throws -> LegacyMigrationReport {
        try await ensureSchema()
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(legacyDBURL.path, &handle, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close_v2(handle) }
            throw AppError(code: .storageFailed, userMessage: "Could not open legacy v1 database read-only.", technicalDetail: msg)
        }
        defer { sqlite3_close_v2(handle) }

        var hasScreenFree = false
        var pragmaStmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "PRAGMA table_info(turns);", -1, &pragmaStmt, nil) == SQLITE_OK, let pragmaStmt {
            defer { sqlite3_finalize(pragmaStmt) }
            while sqlite3_step(pragmaStmt) == SQLITE_ROW {
                if let colPtr = sqlite3_column_text(pragmaStmt, 1), String(cString: colPtr) == "screen_free" {
                    hasScreenFree = true
                }
            }
        }

        let sql = hasScreenFree
            ? "SELECT rowid, session, question, answer, summary, created, screen_free FROM turns ORDER BY rowid;"
            : "SELECT rowid, session, question, answer, summary, created, 0 FROM turns ORDER BY rowid;"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            let msg = String(cString: sqlite3_errmsg(handle))
            throw AppError(code: .storageFailed, userMessage: "Legacy v1 turns table is unreadable.", technicalDetail: msg)
        }
        defer { sqlite3_finalize(stmt) }

        let iso = ISO8601DateFormatter()
        let spaceFmt = DateFormatter()
        spaceFmt.locale = Locale(identifier: "en_US_POSIX")
        spaceFmt.timeZone = TimeZone(secondsFromGMT: 0)
        spaceFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var seenConvs = Set<String>()
        var importedTurns = 0
        var nonScreenFree = 0
        var skipped = 0

        while sqlite3_step(stmt) == SQLITE_ROW {
            let rowid = sqlite3_column_int64(stmt, 0)
            guard let sessionPtr = sqlite3_column_text(stmt, 1),
                  let qPtr = sqlite3_column_text(stmt, 2),
                  let aPtr = sqlite3_column_text(stmt, 3) else {
                skipped += 1
                continue
            }
            let session = String(cString: sessionPtr)
            let question = String(cString: qPtr)
            let answer = String(cString: aPtr)
            let summary = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
            let createdStr = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
            let sfFlag = sqlite3_column_int(stmt, 6) == 1
            let createdAt = iso.date(from: createdStr)?.timeIntervalSince1970
                ?? spaceFmt.date(from: createdStr)?.timeIntervalSince1970
                ?? Date().timeIntervalSince1970

            let convId = "v1-\(session)"
            seenConvs.insert(convId)
            let mode: ScreenContextMode = sfFlag ? .off : .current
            if !sfFlag { nonScreenFree += 1 }

            let title = String((summary.isEmpty ? question : summary).prefix(80))
            _ = try await recordTurn(
                id: "v1-q-\(rowid)",
                conversationId: convId,
                role: "user",
                title: title,
                content: question,
                screenContext: mode,
                source: "legacy_v1",
                createdAt: createdAt,
                skipIfPaused: false
            )
            _ = try await recordTurn(
                id: "v1-a-\(rowid)",
                conversationId: convId,
                role: "assistant",
                title: title,
                content: answer,
                screenContext: mode,
                source: "legacy_v1",
                createdAt: createdAt + 0.001,
                skipIfPaused: false
            )
            importedTurns += 2
        }

        try await logAudit(
            category: "migration",
            action: "legacy_v1_import",
            outcome: "ok",
            detail: "convs=\(seenConvs.count) turns=\(importedTurns) screen_free_0_pairs=\(nonScreenFree)"
        )
        return LegacyMigrationReport(
            conversationsImported: seenConvs.count,
            turnsImported: importedTurns,
            legacyScreenFreeFalseCount: nonScreenFree,
            skippedMalformed: skipped
        )
    }

    // MARK: - Helpers

    private func countValue(_ rows: [[String: SQLiteValue]]) -> Int {
        if case .int(let c)? = rows.first?["cnt"] { return Int(c) }
        return 0
    }

    private static func decodeTurn(_ row: [String: SQLiteValue]) -> MemoryTurnRecord? {
        guard case .text(let id)? = row["id"],
              case .text(let conv)? = row["conversation_id"],
              case .text(let role)? = row["role"],
              case .text(let title)? = row["title"],
              case .text(let content)? = row["content"],
              case .int(let sf)? = row["screen_free"],
              case .text(let modeRaw)? = row["screen_context_mode"],
              let mode = ScreenContextMode(rawValue: modeRaw),
              case .text(let source)? = row["source"],
              case .double(let createdAt)? = row["created_at"] else {
            return nil
        }
        let modelId: String? = { if case .text(let m)? = row["model_id"] { return m } else { return nil } }()
        return MemoryTurnRecord(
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

    private static func decodeFact(_ row: [String: SQLiteValue]) -> FactRecord? {
        guard case .text(let id)? = row["id"],
              case .text(let subject)? = row["subject"],
              case .text(let predicate)? = row["predicate"],
              case .text(let objectText)? = row["object_text"],
              case .double(let confidence)? = row["confidence"],
              case .double(let decayScore)? = row["decay_score"],
              case .int(let sf)? = row["screen_free"],
              case .double(let validFrom)? = row["valid_from"],
              case .double(let createdAt)? = row["created_at"] else {
            return nil
        }
        let entityId: String? = { if case .text(let v)? = row["entity_id"] { return v } else { return nil } }()
        let sourceTurnId: String? = { if case .text(let v)? = row["source_turn_id"] { return v } else { return nil } }()
        let validUntil: Double? = { if case .double(let v)? = row["valid_until"] { return v } else { return nil } }()
        let pinned: Bool = { if case .int(let v)? = row["pinned"] { return v == 1 } else { return false } }()
        let halfLife: Double = { if case .double(let v)? = row["half_life_days"] { return v } else { return 30.0 } }()
        return FactRecord(
            id: id,
            entityId: entityId,
            subject: subject,
            predicate: predicate,
            objectText: objectText,
            confidence: confidence,
            decayScore: decayScore,
            screenFree: sf == 1,
            sourceTurnId: sourceTurnId,
            validFrom: validFrom,
            validUntil: validUntil,
            createdAt: createdAt,
            pinned: pinned,
            halfLifeDays: halfLife
        )
    }
}
