import RotCore
import RotPlatform
import CryptoKit
import Darwin
import Foundation
import PDFKit

public struct IndexedDocument: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let path: String
    public let sha256: String
    public let mimeType: String
    public let byteSize: Int64
    public let chunkCount: Int
    public let redactedSecretsCount: Int
    public let indexedAt: Double
}

public struct DocumentChunkHit: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let documentId: String
    public let documentPath: String
    public let chunkIndex: Int
    public let pageNumber: Int?
    public let content: String
    public let tokenEstimate: Int
    public let score: Double
}

/// Sandboxed local document & repo reader and incremental SQLite indexer.
/// Uses `realpath` anchor checks + descriptor-by-descriptor `O_RDONLY | O_NOFOLLOW | O_NONBLOCK`
/// traversal (zero symlink-swap/TOCTOU escapes), PDFKit extraction, and content-level secret redaction.
public actor DocumentVault {
    public let database: SQLiteDatabase
    private struct TokenKey: Hashable {
        let chunk: String
        let digest: String
    }
    private var tokenCache: [TokenKey: [String]] = [:]
    public func clearTokenCache() { tokenCache.removeAll() }

    private var approvedRoots: [String]
    private var schemaReady = false

    public static let supportedTextExtensions: Set<String> = [
        "txt", "md", "markdown", "mdx", "rst", "tex", "csv", "tsv",
        "json", "yaml", "yml", "toml", "xml", "html", "css", "sql",
        "py", "pyi", "js", "jsx", "ts", "tsx", "vue", "svelte",
        "swift", "m", "mm", "h", "c", "cpp", "hpp", "rs", "go", "rb",
        "java", "kt", "sh", "zsh", "bash", "lua", "r", "scala", "cs",
        "dart", "metal", "glsl", "ino", "jl", "php", "proto", "graphql",
        "tf", "nix", "zig", "log", "cfg", "ini", "rtf"
    ]

    public static let maxTextBytes = 4_000_000
    public static let maxPDFBytes = 20_000_000
    public static let maxPDFPages = 800
    public static let maxRepoFiles = 2_000
    public static let maxChunkChars = 1_800
    public static let chunkOverlapChars = 240

    public init(database: SQLiteDatabase, initialRoots: [URL] = []) {
        self.database = database
        self.approvedRoots = initialRoots.compactMap { Self.canonicalRealPath($0.path) }
    }

    public func ensureSchema() async throws {
        guard !schemaReady else { return }
        try await database.executeScript("""
            CREATE TABLE IF NOT EXISTS approved_doc_roots (
                path TEXT PRIMARY KEY,
                added_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS document_meta (
                document_id TEXT PRIMARY KEY REFERENCES documents(id) ON DELETE CASCADE,
                redacted_secrets INTEGER NOT NULL DEFAULT 0,
                chunk_count INTEGER NOT NULL DEFAULT 0
            );
        """)
        let rows = try await database.query("SELECT path FROM approved_doc_roots;")
        for row in rows {
            if case .text(let p)? = row["path"], !approvedRoots.contains(p) {
                approvedRoots.append(p)
            }
        }
        schemaReady = true
    }

    public func approveRoot(_ url: URL) async throws {
        try await ensureSchema()
        guard let resolved = Self.canonicalRealPath(url.path) else {
            throw AppError(code: .invalidInput, userMessage: "Selected folder or file does not exist.")
        }
        guard !SecretRedactor.isBlockedAbsolutePath(resolved) else {
            throw AppError(code: .securityViolation, userMessage: "Refusing to approve a sensitive credential path.")
        }
        if !approvedRoots.contains(resolved) {
            approvedRoots.append(resolved)
        }
        try await database.execute(
            "INSERT OR IGNORE INTO approved_doc_roots (path, added_at) VALUES (?, ?);",
            bindings: [.text(resolved), .double(Date().timeIntervalSince1970)]
        )
    }

    public func listApprovedRoots() async throws -> [String] {
        try await ensureSchema()
        return approvedRoots
    }

    /// Reads and indexes a single approved file (or supported files inside an approved directory).
    public func indexPath(_ path: String) async throws -> [IndexedDocument] {
        try await ensureSchema()
        let generation = database.memoryGeneration
        let rawEntries = try Self.readApprovedPath(path, roots: approvedRoots)
        let staged = try rawEntries.map { entry in
            try Task.checkCancellation()
            return (entry, entry.pages.map { ($0.pageNumber, Self.segments($0.text)) })
        }
        return try await database.memoryTransaction(generation: generation) { db in
            try staged.map { entry, pages in
                try Task.checkCancellation()
                return try Self.upsertDocument(entry, pages: pages, database: db)
            }
        }
    }

    /// Confirm that each selected file still corresponds to the indexed bytes.
    /// This uses the original approved-root traversal, including no-follow checks.
    public func matches(_ selection: [IndexedDocument]) async throws -> Bool {
        guard !selection.isEmpty else { return true }
        let placeholders = Array(repeating: "?", count: selection.count).joined(separator: ",")
        let rows = try await database.query("SELECT id, path, sha256 FROM documents WHERE id IN (" + placeholders + ")",
                                            bindings: selection.map { .text($0.id) })
        let indexed = Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (String, [String: SQLiteValue])? in
            guard case .text(let id)? = row["id"] else { return nil }
            return (id, row)
        })
        for doc in selection {
            try Task.checkCancellation()
            guard indexed[doc.id]?["sha256"] == .text(doc.sha256), indexed[doc.id]?["path"] == .text(doc.path),
                  try Self.readApprovedPath(doc.path, roots: approvedRoots, digestOnly: true).first?.sha256 == doc.sha256
            else { return false }
        }
        return true
    }

    /// Safely reads an approved file or directory using `O_NOFOLLOW | O_NONBLOCK` descent.
    /// Exposed as a pure static helper for direct security unit testing.
    public struct RawDocumentRead: Sendable {
        public let path: String
        public let mimeType: String
        public let byteSize: Int64
        public let sha256: String
        public let pages: [(pageNumber: Int?, text: String)]
        public let redactedCount: Int
    }

    public static func readApprovedPath(_ targetPath: String, roots: [String], digestOnly: Bool = false) throws -> [RawDocumentRead] {
        guard !roots.isEmpty else {
            throw AppError(
                code: .invalidInput,
                userMessage: "Approve a file or folder before reading local documents.",
                technicalDetail: "approvedRoots empty"
            )
        }
        guard targetPath.hasPrefix("/"), !targetPath.split(separator: "/").contains("..") else {
            throw AppError(code: .securityViolation, userMessage: "Document path must be absolute without traversal segments.")
        }
        // Normalize macOS system root aliases (/var, /tmp, /etc -> /private/...) without
        // resolving any symlink component inside the approved root itself.
        let normalizedTarget = Self.normalizeSystemRootPrefix(targetPath)

        // Match against an approved root string prefix (do NOT follow leaf symlinks before openat!).
        for root in roots {
            guard normalizedTarget == root || normalizedTarget.hasPrefix(root + "/") else { continue }
            let relative: [String]
            if normalizedTarget == root {
                relative = []
            } else {
                relative = String(normalizedTarget.dropFirst(root.count + 1))
                    .split(separator: "/", omittingEmptySubsequences: true)
                    .map(String.init)
            }
            if SecretRedactor.isBlockedPath(relative) {
                throw AppError(
                    code: .securityViolation,
                    userMessage: "Refusing to read sensitive or excluded file path.",
                    technicalDetail: "blocked relative path"
                )
            }

            let rootFD = open(root, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard rootFD >= 0 else {
                throw AppError(code: .securityViolation, userMessage: "Approved document root is unavailable or a symlink.")
            }

            var currentFD = rootFD
            var closed = false
            defer { if !closed { close(currentFD) } }

            for component in relative {
                let childFD = openat(currentFD, component, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                if childFD < 0 {
                    let err = errno
                    if err == ELOOP {
                        throw AppError(
                            code: .securityViolation,
                            userMessage: "Symlinks are blocked when reading local documents.",
                            technicalDetail: "ELOOP on component"
                        )
                    }
                    throw AppError(
                        code: .invalidInput,
                        userMessage: "Document could not be opened safely.",
                        technicalDetail: "openat errno=\(err)"
                    )
                }
                close(currentFD)
                currentFD = childFD
            }

            var st = stat()
            guard fstat(currentFD, &st) == 0 else {
                throw AppError(code: .invalidInput, userMessage: "Could not inspect document metadata.")
            }
            let mode = st.st_mode & S_IFMT
            if mode == S_IFREG {
                let doc = try readRegularFile(fd: currentFD, path: targetPath, fileSize: Int64(st.st_size), digestOnly: digestOnly)
                return [doc]
            } else if mode == S_IFDIR {
                guard !digestOnly else { throw AppError(code: .invalidInput, userMessage: "The file changed into a directory.") }
                var results: [RawDocumentRead] = []
                var budget = maxTextBytes
                closed = true // visitDirectory consumes currentFD
                try readDirectory(fd: currentFD, basePath: targetPath, depth: 0, remainingBytes: &budget, results: &results)
                return results
            } else {
                throw AppError(code: .securityViolation, userMessage: "Only regular files and directories are supported.")
            }
        }

        throw AppError(
            code: .securityViolation,
            userMessage: "Document is outside approved folders.",
            technicalDetail: "outside roots"
        )
    }

    private static func readDirectory(
        fd: CInt,
        basePath: String,
        depth: Int,
        remainingBytes: inout Int,
        results: inout [RawDocumentRead]
    ) throws {
        guard depth <= 16 else {
            close(fd)
            return
        }
        guard let dir = fdopendir(fd) else {
            close(fd)
            return
        }
        defer { closedir(dir) }

        let dirFD = dirfd(dir)
        var names: [String] = []
        while let ent = readdir(dir) {
            let name = withUnsafePointer(to: ent.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." || name.isEmpty { continue }
            if SecretRedactor.isBlockedPath([name]) { continue }
            names.append(name)
        }
        names.sort()

        for name in names {
            if results.count >= maxRepoFiles || remainingBytes <= 0 { break }
            let childFD = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if childFD < 0 { continue } // skip unreadable or symlinked entries safely
            var st = stat()
            if fstat(childFD, &st) != 0 {
                close(childFD)
                continue
            }
            let childPath = basePath + "/" + name
            let mode = st.st_mode & S_IFMT
            if mode == S_IFDIR {
                try readDirectory(fd: childFD, basePath: childPath, depth: depth + 1, remainingBytes: &remainingBytes, results: &results)
            } else if mode == S_IFREG {
                defer { close(childFD) }
                if isSupportedFile(name) {
                    if let doc = try? readRegularFile(fd: childFD, path: childPath, fileSize: Int64(st.st_size)) {
                        remainingBytes -= Int(min(Int64(remainingBytes), doc.byteSize))
                        results.append(doc)
                    }
                }
            } else {
                close(childFD)
            }
        }
    }

    private static func isSupportedFile(_ name: String) -> Bool {
        let lower = name.lowercased()
        if ["readme", "license", "makefile", "dockerfile"].contains(lower) {
            return true
        }
        let ext = (lower as NSString).pathExtension
        return ext == "pdf" || supportedTextExtensions.contains(ext)
    }

    private static func readRegularFile(fd: CInt, path: String, fileSize: Int64, digestOnly: Bool = false) throws -> RawDocumentRead {
        let lower = path.lowercased()
        let isPDF = lower.hasSuffix(".pdf")
        if !isPDF && !isSupportedFile((path as NSString).lastPathComponent) {
            throw AppError(code: .invalidInput, userMessage: "Unsupported document type.")
        }
        let limit = isPDF ? maxPDFBytes : maxTextBytes
        guard fileSize <= Int64(limit) else {
            throw AppError(code: .invalidInput, userMessage: "Document exceeds the supported size limit.")
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                data.append(buffer, count: n)
                if data.count > limit {
                    throw AppError(code: .invalidInput, userMessage: "Document exceeds the supported size limit.")
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw AppError(code: .invalidInput, userMessage: "Failed while reading local document.")
            }
        }

        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if digestOnly {
            return RawDocumentRead(path: path, mimeType: "", byteSize: Int64(data.count), sha256: digest,
                                   pages: [], redactedCount: 0)
        }
        if isPDF {
            let (pages, redactedCount) = try extractPDFPages(data: data)
            return RawDocumentRead(
                path: path,
                mimeType: "application/pdf",
                byteSize: Int64(data.count),
                sha256: digest,
                pages: pages,
                redactedCount: redactedCount
            )
        } else {
            guard !data.contains(0) else {
                throw AppError(code: .invalidInput, userMessage: "Binary files are not supported.")
            }
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                throw AppError(code: .invalidInput, userMessage: "Document text encoding is unsupported.")
            }
            let scrubbed = SecretRedactor.redact(text)
            return RawDocumentRead(
                path: path,
                mimeType: "text/plain",
                byteSize: Int64(data.count),
                sha256: digest,
                pages: [(nil, scrubbed.text)],
                redactedCount: scrubbed.redactedCount
            )
        }
    }

    private static func extractPDFPages(data: Data) throws -> ([(Int?, String)], Int) {
        guard let pdf = PDFDocument(data: data) else {
            throw AppError(code: .invalidInput, userMessage: "PDF file could not be parsed.")
        }
        guard !pdf.isEncrypted else {
            throw AppError(code: .invalidInput, userMessage: "Encrypted PDFs are not supported.")
        }
        guard pdf.pageCount <= maxPDFPages else {
            throw AppError(code: .invalidInput, userMessage: "PDF exceeds \(maxPDFPages) pages.")
        }
        var pages: [(Int?, String)] = []
        var totalRedacted = 0
        var totalChars = 0
        for idx in 0..<pdf.pageCount {
            guard let raw = pdf.page(at: idx)?.string, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            let scrubbed = SecretRedactor.redact(raw)
            totalRedacted += scrubbed.redactedCount
            totalChars += scrubbed.text.count
            if totalChars > maxTextBytes {
                break
            }
            pages.append((idx + 1, scrubbed.text))
        }
        guard !pages.isEmpty else {
            throw AppError(code: .invalidInput, userMessage: "PDF has no extractable text.")
        }
        return (pages, totalRedacted)
    }

    private static func upsertDocument(_ entry: RawDocumentRead, pages: [(Int?, [Segment])],
                                       database: isolated SQLiteDatabase) throws -> IndexedDocument {
        let now = Date().timeIntervalSince1970
        let existing = try database.query(
            "SELECT d.id, d.sha256, COALESCE(m.chunk_count, 0) AS chunk_count, (SELECT count(*) FROM doc_chunks c WHERE c.document_id=d.id AND c.start_offset IS NOT NULL AND c.end_offset IS NOT NULL) AS covered, COALESCE(m.redacted_secrets, 0) AS redacted FROM documents d LEFT JOIN document_meta m ON m.document_id = d.id WHERE d.path = ?;",
            bindings: [.text(entry.path)]
        )
        if let row = existing.first,
           case .text(let id)? = row["id"],
           case .text(let oldHash)? = row["sha256"],
           oldHash == entry.sha256,
           case .int(let chunks)? = row["chunk_count"], chunks > 0, row["covered"] == .int(chunks),
           case .int(let red)? = row["redacted"] {
            return IndexedDocument(
                id: id,
                path: entry.path,
                sha256: entry.sha256,
                mimeType: entry.mimeType,
                byteSize: entry.byteSize,
                chunkCount: Int(chunks),
                redactedSecretsCount: Int(red),
                indexedAt: now
            )
        }

        let docId: String
        if let row = existing.first, case .text(let oldId)? = row["id"] {
            docId = oldId
            try database.execute("DELETE FROM memory_embeddings WHERE item_type='doc_chunk' AND item_id IN (SELECT id FROM doc_chunks WHERE document_id=?)", bindings: [.text(docId)])
            try database.execute("DELETE FROM doc_chunks WHERE document_id = ?;", bindings: [.text(docId)])
            try database.execute(
                "UPDATE documents SET sha256 = ?, mime_type = ?, byte_size = ?, indexed_at = ? WHERE id = ?;",
                bindings: [.text(entry.sha256), .text(entry.mimeType), .int(entry.byteSize), .double(now), .text(docId)]
            )
        } else {
            docId = UUID().uuidString.lowercased()
            try database.execute(
                "INSERT INTO documents (id, path, sha256, mime_type, byte_size, indexed_at) VALUES (?, ?, ?, ?, ?, ?);",
                bindings: [.text(docId), .text(entry.path), .text(entry.sha256), .text(entry.mimeType), .int(entry.byteSize), .double(now)]
            )
        }

        var chunkIndex = 0
        for (pageNumber, chunks) in pages {
            for chunk in chunks {
                try Task.checkCancellation()
                let estTokens = max(1, Int((Double(chunk.end - chunk.start) / 3.6).rounded(.up)))
                try database.execute(
                    """
                    INSERT INTO doc_chunks (id, document_id, chunk_index, page_number, content, token_estimate, start_offset, end_offset)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .text(UUID().uuidString.lowercased()),
                        .text(docId),
                        .int(Int64(chunkIndex)),
                        pageNumber.map { .int(Int64($0)) } ?? .null,
                        .text(chunk.text),
                        .int(Int64(estTokens)), .int(Int64(chunk.start)), .int(Int64(chunk.end))
                    ]
                )
                chunkIndex += 1
            }
        }

        guard chunkIndex > 0, try database.query("SELECT count(*) AS n FROM doc_chunks WHERE document_id=?",
            bindings: [.text(docId)]).first?["n"] == .int(Int64(chunkIndex)) else {
            throw AppError(code: .invalidInput, userMessage: "The file has no readable text or indexing was incomplete.")
        }
        try database.execute(
            """
            INSERT INTO document_meta (document_id, redacted_secrets, chunk_count) VALUES (?, ?, ?)
            ON CONFLICT(document_id) DO UPDATE SET redacted_secrets = excluded.redacted_secrets, chunk_count = excluded.chunk_count;
            """,
            bindings: [.text(docId), .int(Int64(entry.redactedCount)), .int(Int64(chunkIndex))]
        )

        return IndexedDocument(
            id: docId,
            path: entry.path,
            sha256: entry.sha256,
            mimeType: entry.mimeType,
            byteSize: entry.byteSize,
            chunkCount: chunkIndex,
            redactedSecretsCount: entry.redactedCount,
            indexedAt: now
        )
    }

    struct Segment: Sendable {
        let text: String
        let start: Int
        let end: Int
    }

    /// Half-open Character offsets into a redacted, trimmed page with LF newlines.
    /// Prefer paragraph boundaries. Hard splits overlap by up to 240 Characters.
    static func segments(_ text: String, maxChars: Int = maxChunkChars, overlapChars: Int = chunkOverlapChars) -> [Segment] {
        guard maxChars > 0 else { return [] }
        let source = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        var chunks: [Segment] = []
        var left = source.startIndex, offset = 0
        var lastEnd = source.startIndex
        while left < source.endIndex {
            let limit = source.index(left, offsetBy: maxChars, limitedBy: source.endIndex) ?? source.endIndex
            var end = limit
            if limit < source.endIndex, let split = source[left..<limit].range(of: "\n\n", options: .backwards),
               split.upperBound > lastEnd { end = split.upperBound }
            let length = source.distance(from: left, to: end)
            chunks.append(Segment(text: String(source[left..<end]), start: offset, end: offset + length))
            if end == source.endIndex { break }
            let overlap = end == limit ? min(max(0, overlapChars), length - 1) : 0
            left = source.index(end, offsetBy: -overlap)
            lastEnd = end
            offset += length - overlap
        }
        return chunks
    }

    public static func chunkText(_ text: String, maxChars: Int = maxChunkChars, overlapChars: Int = chunkOverlapChars) -> [String] {
        segments(text, maxChars: maxChars, overlapChars: overlapChars).map(\.text)
    }

    /// BM25-inspired chunk retrieval across indexed documents.
    public func searchChunks(query: String, documentPaths: [String]? = nil, revisions: [String: String]? = nil, limit: Int = 8) async throws -> [DocumentChunkHit] {
        try await ensureSchema()
        if documentPaths?.isEmpty == true { return [] }
        var clause = documentPaths.map { paths in
            " WHERE d.path IN (" + Array(repeating: "?", count: paths.count).joined(separator: ",") + ")"
        } ?? ""
        var bindings = (documentPaths ?? []).map(SQLiteValue.text)
        if let revisions {
            guard !revisions.isEmpty && revisions.count == documentPaths?.count else {
                throw AppError(code: .privacyBlocked, userMessage: "An attachment changed. Attach it again.")
            }
            clause += " AND (d.id,d.sha256) IN (VALUES " + Array(repeating: "(?,?)", count: revisions.count).joined(separator: ",") + ")"
            for (id, digest) in revisions { bindings += [.text(id), .text(digest)] }
        }
        let rows = try await database.query("""
            SELECT c.id, c.document_id, d.path, d.sha256, c.chunk_index, c.page_number, c.content, c.token_estimate
            FROM doc_chunks c JOIN documents d ON d.id = c.document_id
            """ + clause + " ORDER BY d.path, c.chunk_index", bindings: bindings)
        if let revisions {
            let matched = Set(rows.compactMap { row -> String? in
                guard case .text(let id)? = row["document_id"] else { return nil }
                return id
            })
            guard revisions.count == documentPaths?.count, matched == Set(revisions.keys),
                  rows.allSatisfy({ row in
                      guard case .text(let id)? = row["document_id"], case .text(let hash)? = row["sha256"] else { return false }
                      return revisions[id] == hash
                  }) else {
                throw AppError(code: .privacyBlocked, userMessage: "An attachment changed. Attach it again.")
            }
        }
        let queryTerms = Set(
            query.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 2 }
        )

        var filtered: [(id: String, docId: String, path: String, idx: Int, page: Int?, content: String, est: Int, tokens: [String])] = []
        var docFreq: [String: Int] = [:]
        var totalLen = 0

        for row in rows {
            guard case .text(let id)? = row["id"],
                  case .text(let docId)? = row["document_id"],
                  case .text(let path)? = row["path"],
                  case .int(let idx)? = row["chunk_index"],
                  case .text(let content)? = row["content"],
                  case .int(let est)? = row["token_estimate"] else { continue }
            let page: Int? = { if case .int(let p)? = row["page_number"] { return Int(p) } else { return nil } }()
            try Task.checkCancellation()
            guard case .text(let digest)? = row["sha256"] else { continue }
            let key = TokenKey(chunk: id, digest: digest)
            let tokens: [String]
            if let cached = tokenCache[key] {
                tokens = cached
            } else {
                tokens = content.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 }
                if tokenCache.count >= 256 { tokenCache.removeAll(keepingCapacity: true) }
                tokenCache[key] = tokens
            }
            totalLen += tokens.count
            for t in Set(tokens) where queryTerms.contains(t) {
                docFreq[t, default: 0] += 1
            }
            filtered.append((id, docId, path, Int(idx), page, content, Int(est), tokens))
        }

        guard !filtered.isEmpty else { return [] }
        let nDocs = Double(filtered.count)
        let avgDL = max(1.0, Double(totalLen) / nDocs)
        let k1 = 1.2
        let b = 0.75

        var hits: [DocumentChunkHit] = []
        for item in filtered {
            if queryTerms.isEmpty {
                hits.append(DocumentChunkHit(id: item.id, documentId: item.docId, documentPath: item.path, chunkIndex: item.idx, pageNumber: item.page, content: item.content, tokenEstimate: item.est, score: 0.01))
                continue
            }
            var tfMap: [String: Int] = [:]
            for t in item.tokens where queryTerms.contains(t) {
                tfMap[t, default: 0] += 1
            }
            guard !tfMap.isEmpty else { continue }
            let dl = Double(item.tokens.count)
            var score = 0.0
            for (term, tf) in tfMap.sorted(by: { $0.key < $1.key }) {
                let df = Double(docFreq[term] ?? 1)
                let idf = log(1.0 + (nDocs - df + 0.5) / (df + 0.5))
                let denom = Double(tf) + k1 * (1.0 - b + b * dl / avgDL)
                score += idf * (Double(tf) * (k1 + 1.0)) / denom
            }
            hits.append(DocumentChunkHit(
                id: item.id,
                documentId: item.docId,
                documentPath: item.path,
                chunkIndex: item.idx,
                pageNumber: item.page,
                content: item.content,
                tokenEstimate: item.est,
                score: score
            ))
        }
        hits.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return ($0.documentPath, $0.chunkIndex) < ($1.documentPath, $1.chunkIndex)
        }
        return Array(hits.prefix(max(1, limit)))
    }

    private static func normalizeSystemRootPrefix(_ path: String) -> String {
        for prefix in ["/var/", "/tmp/", "/etc/"] {
            if path.hasPrefix(prefix) {
                return "/private" + path
            }
        }
        if path == "/var" || path == "/tmp" || path == "/etc" {
            return "/private" + path
        }
        return path
    }

    private static func canonicalRealPath(_ path: String) -> String? {
        guard let cstr = realpath(path, nil) else { return nil }
        defer { free(cstr) }
        return String(cString: cstr)
    }
}
