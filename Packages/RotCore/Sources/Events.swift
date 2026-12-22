import Foundation

public struct SpeechCue: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let stepIndex: Int
    public let wordOffset: Int?
    public let atSeconds: Double?
    public let action: String
    public let target: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        stepIndex: Int,
        wordOffset: Int? = nil,
        atSeconds: Double? = nil,
        action: String,
        target: String? = nil
    ) {
        self.id = id
        self.stepIndex = stepIndex
        self.wordOffset = wordOffset
        self.atSeconds = atSeconds
        self.action = action
        self.target = target
    }
}

public struct FollowUpChip: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let label: String
    public let prompt: String

    public init(
        id: String = UUID().uuidString.lowercased(),
        label: String,
        prompt: String
    ) {
        self.id = id
        self.label = label
        self.prompt = prompt
    }
}

public struct Citation: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let url: String
    public let snippet: String?
    public let source: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        title: String,
        url: String,
        snippet: String? = nil,
        source: String? = nil
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.snippet = snippet
        self.source = source
    }
}

public struct TurnStartPayload: Codable, Equatable, Sendable {
    public let turnId: TurnID
    public let sessionId: String
    public let screenContext: ScreenContextMode
    public let privacyMode: PrivacyMode

    public init(
        turnId: TurnID,
        sessionId: String,
        screenContext: ScreenContextMode,
        privacyMode: PrivacyMode
    ) {
        self.turnId = turnId
        self.sessionId = sessionId
        self.screenContext = screenContext
        self.privacyMode = privacyMode
    }
}

public struct TextDeltaPayload: Codable, Equatable, Sendable {
    public let turnId: TurnID
    public let delta: String
    public let isFinal: Bool

    public init(turnId: TurnID, delta: String, isFinal: Bool = false) {
        self.turnId = turnId
        self.delta = delta
        self.isFinal = isFinal
    }
}

public struct ToolCallPayload: Codable, Equatable, Sendable {
    public let callId: String
    public let name: String
    public let arguments: JSONValue
    public let riskTier: RiskTier

    public init(callId: String = UUID().uuidString.lowercased(), name: String, arguments: JSONValue, riskTier: RiskTier = .t0Read) {
        self.callId = callId
        self.name = name
        self.arguments = arguments
        self.riskTier = riskTier
    }
}

public struct ToolResultPayload: Codable, Equatable, Sendable {
    public let callId: String
    public let name: String
    public let ok: Bool
    public let summary: String
    public let payload: JSONValue?

    public init(callId: String, name: String, ok: Bool, summary: String, payload: JSONValue? = nil) {
        self.callId = callId
        self.name = name
        self.ok = ok
        self.summary = summary
        self.payload = payload
    }
}

public struct UsagePayload: Codable, Equatable, Sendable {
    public let provider: ProviderKind
    public let modelId: String
    public let inputTokens: Int
    public let outputTokens: Int
    public let estimatedCostUSD: Double?
    public let reasoningSetting: String?
    public let ttftMs: Int?
    public let totalMs: Int?

    public init(
        provider: ProviderKind,
        modelId: String,
        inputTokens: Int,
        outputTokens: Int,
        estimatedCostUSD: Double? = nil,
        reasoningSetting: String? = nil,
        ttftMs: Int? = nil,
        totalMs: Int? = nil
    ) {
        self.provider = provider
        self.modelId = modelId
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.reasoningSetting = reasoningSetting
        self.ttftMs = ttftMs
        self.totalMs = totalMs
    }
}

public struct TurnCancelledPayload: Codable, Equatable, Sendable {
    public let turnId: TurnID
    public let reason: String

    public init(turnId: TurnID, reason: String) {
        self.turnId = turnId
        self.reason = reason
    }
}

public struct TurnEndPayload: Codable, Equatable, Sendable {
    public let turnId: TurnID
    public let finalText: String
    public let completedAt: Date

    public init(turnId: TurnID, finalText: String, completedAt: Date = Date()) {
        self.turnId = turnId
        self.finalText = finalText
        self.completedAt = completedAt
    }
}

/// Canonical dotted event taxonomy (C4). No server-side TTS audio base64 proxying.
public enum RotEvent: Equatable, Sendable {
    case turnStart(TurnStartPayload)
    case textDelta(TextDeltaPayload)
    case toolCall(ToolCallPayload)
    case toolResult(ToolResultPayload)
    case drawMark(DrawMark)
    case citations([Citation])
    case followups([FollowUpChip])
    case consentRequest(ConsentRequest)
    case usage(UsagePayload)
    case turnError(AppError)
    case turnCancelled(TurnCancelledPayload)
    case turnEnd(TurnEndPayload)

    public var typeName: String {
        switch self {
        case .turnStart: "turn.start"
        case .textDelta: "text.delta"
        case .toolCall: "tool.call"
        case .toolResult: "tool.result"
        case .drawMark: "draw.mark"
        case .citations: "citations"
        case .followups: "followups"
        case .consentRequest: "consent.request"
        case .usage: "usage"
        case .turnError: "turn.error"
        case .turnCancelled: "turn.cancelled"
        case .turnEnd: "turn.end"
        }
    }

    public var isCritical: Bool {
        switch self {
        case .consentRequest, .turnError, .turnCancelled, .turnEnd: true
        default: false
        }
    }
}

extension RotEvent: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, payload
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "turn.start": self = .turnStart(try container.decode(TurnStartPayload.self, forKey: .payload))
        case "text.delta": self = .textDelta(try container.decode(TextDeltaPayload.self, forKey: .payload))
        case "tool.call": self = .toolCall(try container.decode(ToolCallPayload.self, forKey: .payload))
        case "tool.result": self = .toolResult(try container.decode(ToolResultPayload.self, forKey: .payload))
        case "draw.mark": self = .drawMark(try container.decode(DrawMark.self, forKey: .payload))
        case "citations": self = .citations(try container.decode([Citation].self, forKey: .payload))
        case "followups": self = .followups(try container.decode([FollowUpChip].self, forKey: .payload))
        case "consent.request": self = .consentRequest(try container.decode(ConsentRequest.self, forKey: .payload))
        case "usage": self = .usage(try container.decode(UsagePayload.self, forKey: .payload))
        case "turn.error": self = .turnError(try container.decode(AppError.self, forKey: .payload))
        case "turn.cancelled": self = .turnCancelled(try container.decode(TurnCancelledPayload.self, forKey: .payload))
        case "turn.end": self = .turnEnd(try container.decode(TurnEndPayload.self, forKey: .payload))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown RotEvent type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(typeName, forKey: .type)
        switch self {
        case .turnStart(let v): try container.encode(v, forKey: .payload)
        case .textDelta(let v): try container.encode(v, forKey: .payload)
        case .toolCall(let v): try container.encode(v, forKey: .payload)
        case .toolResult(let v): try container.encode(v, forKey: .payload)
        case .drawMark(let v): try container.encode(v, forKey: .payload)
        case .citations(let v): try container.encode(v, forKey: .payload)
        case .followups(let v): try container.encode(v, forKey: .payload)
        case .consentRequest(let v): try container.encode(v, forKey: .payload)
        case .usage(let v): try container.encode(v, forKey: .payload)
        case .turnError(let v): try container.encode(v, forKey: .payload)
        case .turnCancelled(let v): try container.encode(v, forKey: .payload)
        case .turnEnd(let v): try container.encode(v, forKey: .payload)
        }
    }
}

public struct EventEnvelope: Codable, Equatable, Sendable {
    public let seq: UInt64
    public let sessionId: String
    public let turnId: TurnID?
    public let timestamp: Date
    public let event: RotEvent

    public init(seq: UInt64, sessionId: String, turnId: TurnID?, timestamp: Date = Date(), event: RotEvent) {
        self.seq = seq
        self.sessionId = sessionId
        self.turnId = turnId
        self.timestamp = timestamp
        self.event = event
    }
}

public struct EventBusStats: Equatable, Sendable {
    public let subscriberCount: Int
    public let totalPublished: UInt64
    public let totalDropped: UInt64
    public let criticalDropped: UInt64

    public init(subscriberCount: Int, totalPublished: UInt64, totalDropped: UInt64, criticalDropped: UInt64) {
        self.subscriberCount = subscriberCount
        self.totalPublished = totalPublished
        self.totalDropped = totalDropped
        self.criticalDropped = criticalDropped
    }
}

public protocol EventSubscribing: Sendable {
    func subscribe(sessionId: String?) async -> AsyncStream<EventEnvelope>
}

/// Bounded backpressure broadcaster with exact drop accounting — zero silent drops.
public actor EventBus: EventSubscribing {
    private struct Subscriber {
        let sessionFilter: String?
        let continuation: AsyncStream<EventEnvelope>.Continuation
        var dropped: UInt64 = 0
    }

    private let maxBufferPerSubscriber: Int
    private let onDrop: (@Sendable (EventEnvelope, UInt64) -> Void)?
    private var nextSeq: UInt64 = 1
    private var subscribers: [UUID: Subscriber] = [:]
    private var totalPublished: UInt64 = 0
    private var totalDropped: UInt64 = 0
    private var criticalDropped: UInt64 = 0
    private var lastCriticalByTurn: [TurnID: EventEnvelope] = [:]
    private let maxCriticalHistory: Int

    public init(
        maxBufferPerSubscriber: Int = 256,
        maxCriticalHistory: Int = 128,
        onDrop: (@Sendable (EventEnvelope, UInt64) -> Void)? = nil
    ) {
        self.maxCriticalHistory = max(0, maxCriticalHistory)
        self.maxBufferPerSubscriber = max(1, maxBufferPerSubscriber)
        self.onDrop = onDrop
    }

    public func subscribe(sessionId: String? = nil) -> AsyncStream<EventEnvelope> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(maxBufferPerSubscriber)) { continuation in
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
            self.addSubscriber(id: id, sessionFilter: sessionId, continuation: continuation)
        }
    }

    private func addSubscriber(id: UUID, sessionFilter: String?, continuation: AsyncStream<EventEnvelope>.Continuation) {
        subscribers[id] = Subscriber(sessionFilter: sessionFilter, continuation: continuation)
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    @discardableResult
    public func publish(
        sessionId: String,
        turnId: TurnID? = nil,
        event: RotEvent,
        timestamp: Date = Date()
    ) -> EventEnvelope {
        let envelope = EventEnvelope(seq: nextSeq, sessionId: sessionId, turnId: turnId, timestamp: timestamp, event: event)
        nextSeq += 1
        totalPublished += 1

        if maxCriticalHistory > 0, event.isCritical, let turnId {
            lastCriticalByTurn[turnId] = envelope
            if lastCriticalByTurn.count > maxCriticalHistory {
                if let oldestKey = lastCriticalByTurn.min(by: { $0.value.seq < $1.value.seq })?.key {
                    lastCriticalByTurn.removeValue(forKey: oldestKey)
                }
            }
        }

        for id in Array(subscribers.keys) {
            guard var sub = subscribers[id] else { continue }
            if let filter = sub.sessionFilter, filter != sessionId { continue }
            let result = sub.continuation.yield(envelope)
            if case .dropped(let droppedEnvelope) = result {
                sub.dropped += 1
                totalDropped += 1
                if droppedEnvelope.event.isCritical {
                    criticalDropped += 1
                }
                subscribers[id] = sub
                onDrop?(droppedEnvelope, totalDropped)
            }
        }
        return envelope
    }

    public func lastCriticalEvent(for turnId: TurnID) -> EventEnvelope? {
        lastCriticalByTurn[turnId]
    }

    public func stats() -> EventBusStats {
        EventBusStats(
            subscriberCount: subscribers.count,
            totalPublished: totalPublished,
            totalDropped: totalDropped,
            criticalDropped: criticalDropped
        )
    }

    public func finishAll() {
        for sub in subscribers.values {
            sub.continuation.finish()
        }
        subscribers.removeAll()
    }
}
