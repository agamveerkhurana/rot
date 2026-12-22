import RotCore
import RotPlatform
import Foundation
import Testing
@testable import RotContext

@Suite("Attachment revisions")
struct DocumentRevisionTests {
    @Test(arguments: [1799, 1800, 1801, 3600, 100000])
    func noLostParagraphTail(length: Int) {
        for prefix in ["", "# Introduction\n\n"] {
            let text = prefix + String(repeating: "👩🏽‍💻", count: length - 1) + "終"
            let chunks = DocumentVault.chunkText(text)
            #expect(chunks.last?.last == "終")
            #expect(chunks.allSatisfy { $0.count <= 1800 })
            var rebuilt = ""
            var cursor = 0
            for segment in DocumentVault.segments(text) {
                #expect(segment.start <= cursor && segment.end > cursor)
                #expect(segment.end - segment.start == segment.text.count)
                #expect(cursor - segment.start <= 240)
                rebuilt.append(contentsOf: segment.text.dropFirst(cursor - segment.start))
                cursor = segment.end
            }
            #expect(rebuilt == text)
        }
    }

    @Test func failedReplacementKeepsPreviousRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("notes.md")
        let db = try SQLiteDatabase(inMemory: true)
        let vault = DocumentVault(database: db, initialRoots: [root])
        try "EarlierMarker".write(to: file, atomically: true, encoding: .utf8)
        let old = try #require(try await vault.indexPath(file.path).first)
        try await db.executeScript("""
            CREATE TRIGGER halfway BEFORE INSERT ON doc_chunks WHEN NEW.chunk_index=1
            BEGIN SELECT RAISE(ABORT,'interrupted'); END;
            """)
        try String(repeating: "LaterMarker ", count: 600).write(to: file, atomically: true, encoding: .utf8)
        await #expect(throws: (any Error).self) { try await vault.indexPath(file.path) }
        #expect(try await vault.searchChunks(query: "EarlierMarker").count == 1)
        #expect(try await vault.searchChunks(query: "LaterMarker").isEmpty)
        let rows = try await db.query("SELECT sha256 FROM documents")
        #expect(rows.first?["sha256"] == .text(old.sha256))
        try await db.execute("DROP TRIGGER halfway")
        let new = try #require(try await vault.indexPath(file.path).first)
        #expect(old.sha256 != new.sha256)
        #expect(try await vault.searchChunks(query: "EarlierMarker").isEmpty)
        #expect(try await vault.searchChunks(query: "LaterMarker").count > 1)
    }
}
