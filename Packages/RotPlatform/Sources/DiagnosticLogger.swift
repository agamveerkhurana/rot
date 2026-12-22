import RotCore
import Foundation
import OSLog

public struct DiagnosticEntry: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let level: String
    public let category: String
    public let event: String
    public let detail: String?

    public init(timestamp: Date = Date(), level: String, category: String, event: String, detail: String?) {
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.event = event
        self.detail = detail.map(AppError.redact)
    }
}

/// Content-free ring buffer logger backed by OSLog (zero tokens, screenshots, or transcripts).
public final class DiagnosticLogger: Sendable {
    public let category: String
    private let osLogger: Logger
    private static let sharedBuffer = RingBuffer(capacity: 500)

    public init(subsystem: String = "io.github.agamveerkhurana.rot", category: String) {
        self.category = category
        self.osLogger = Logger(subsystem: subsystem, category: category)
    }

    public func info(_ event: String, detail: String? = nil) {
        let safeDetail = detail.map(AppError.redact)
        osLogger.info("\(event, privacy: .public) \(safeDetail ?? "", privacy: .public)")
        Self.sharedBuffer.append(DiagnosticEntry(level: "info", category: category, event: event, detail: safeDetail))
    }

    public func warning(_ event: String, detail: String? = nil) {
        let safeDetail = detail.map(AppError.redact)
        osLogger.warning("\(event, privacy: .public) \(safeDetail ?? "", privacy: .public)")
        Self.sharedBuffer.append(DiagnosticEntry(level: "warning", category: category, event: event, detail: safeDetail))
    }

    public func error(_ event: String, detail: String? = nil) {
        let safeDetail = detail.map(AppError.redact)
        osLogger.error("\(event, privacy: .public) \(safeDetail ?? "", privacy: .public)")
        Self.sharedBuffer.append(DiagnosticEntry(level: "error", category: category, event: event, detail: safeDetail))
    }

    public static func snapshot() -> [DiagnosticEntry] {
        sharedBuffer.snapshot()
    }

    public static func exportRedactedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(snapshot())
    }

    private final class RingBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private let capacity: Int
        private var entries: [DiagnosticEntry] = []

        init(capacity: Int) {
            self.capacity = capacity
        }

        func append(_ entry: DiagnosticEntry) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= capacity {
                entries.removeFirst()
            }
            entries.append(entry)
        }

        func snapshot() -> [DiagnosticEntry] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }
    }
}
