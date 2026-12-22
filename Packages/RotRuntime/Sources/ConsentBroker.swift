import RotCore
import Foundation

/// Register before publishing. A buffered, one-shot stream also handles a click
/// made during presentation, before the requesting task starts reading.
public actor ConsentBroker {
    private struct Grant: Hashable {
        let kind: ConsentKind
        let destination: String
        let screen: Bool
        let scope: String
        let risk: RiskTier

        init?(_ request: ConsentRequest) {
            guard request.allowsSessionApproval, let scope = request.scopeID, !scope.isEmpty else { return nil }
            self.scope = scope
            kind = request.kind
            destination = request.destination
            screen = request.includesScreen
            risk = request.riskTier
        }
    }

    private struct Pending {
        let request: ConsentRequest
        let deadline: ContinuousClock.Instant
        let reply: AsyncStream<ConsentDecision>.Continuation
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private let wallTime: @Sendable () -> Date
    // Remember consumed IDs only while a replay of the original card could be timely.
    private var registered: [String: ContinuousClock.Instant] = [:]
    private var pending: [String: Pending] = [:]
    private var grants: Set<Grant> = []
    private var generation = UUID()

    public init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                wallTime: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        self.wallTime = wallTime
    }

    public var isWaiting: Bool { !pending.isEmpty }

    public func isPreapproved(_ request: ConsentRequest) -> Bool {
        guard request.expiresAt > wallTime(), let grant = Grant(request) else { return false }
        return grants.contains(grant)
    }

    public func decision(for request: ConsentRequest, present: @Sendable () async -> Void = {}) async -> ConsentDecision {
        let remaining = request.expiresAt.timeIntervalSince(wallTime())
        let instant = now()
        registered = registered.filter { $0.value > instant }
        guard remaining.isFinite, remaining > 0, !Task.isCancelled, pending[request.id] == nil,
              registered[request.id] == nil else { return .deny }
        let deadline = instant.advanced(by: .seconds(remaining))
        registered[request.id] = deadline
        if isPreapproved(request) { return .allowForSession }
        let epoch = generation
        let (stream, reply) = AsyncStream<ConsentDecision>.makeStream(bufferingPolicy: .bufferingOldest(1))
        pending[request.id] = Pending(request: request, deadline: deadline, reply: reply)
        let timer = Task {
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            self.expireDueRequests()
        }
        defer {
            timer.cancel()
            pending.removeValue(forKey: request.id)?.reply.finish()
        }
        await present()
        let answer = await stream.first { _ in true } ?? .deny
        guard !Task.isCancelled, epoch == generation, now() < deadline else { return .deny }
        if answer == .allowForSession, let grant = Grant(request) { grants.insert(grant) }
        return answer
    }

    func expireDueRequests() {
        let instant = now()
        for (id, card) in pending where instant >= card.deadline {
            answer(id: id, .deny)
        }
    }

    public func answer(id: String, _ decision: ConsentDecision) {
        guard let card = pending.removeValue(forKey: id) else { return }
        let permitted = now() < card.deadline && decision.isPermitted(for: card.request)
        card.reply.yield(permitted ? decision : .deny)
        card.reply.finish()
    }

    public func revokeSessionGrants() {
        generation = UUID()
        grants.removeAll()
        for card in pending.values { card.reply.finish() }
        pending.removeAll()
    }
}
