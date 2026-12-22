import RotCore
import RotRuntime
import Foundation
import Testing
import os

@Suite("Registered consent", .timeLimit(.minutes(1)))
struct ConsentBoundaryTests {
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func card(scope: String? = "original", screen: Bool = false, risk: RiskTier = .t1Reversible) -> ConsentRequest {
        ConsentRequest(kind: .cloudShare, destination: "Test", payloadSummary: "Question", riskTier: risk,
                       includesScreen: screen, scopeID: scope, createdAt: date, ttlSeconds: 10)
    }

    @Test(arguments: [9, 10, 11])
    func monotonicDeadlineAndImmediateClick(elapsed: Int) async {
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let broker = ConsentBroker(now: { clock.withLock { $0 } }, wallTime: { date })
        let request = card()
        let result = await broker.decision(for: request) {
            clock.withLock { $0 = $0.advanced(by: .seconds(elapsed)) }
            await broker.answer(id: request.id, .allowForSession)
            await broker.answer(id: request.id, .deny)
        }
        #expect(result == (elapsed < 10 ? .allowForSession : .deny))
        #expect(await broker.isPreapproved(card()) == (elapsed < 10))
        #expect(await !broker.isWaiting)
    }

    @Test func unknownDuplicateAndCancelledClicksNeverGrant() async {
        let broker = ConsentBroker(wallTime: { date })
        let request = card()
        await broker.answer(id: request.id, .allowForSession)
        #expect(await !broker.isPreapproved(card()))
        let result = await broker.decision(for: request) {
            await broker.answer(id: request.id, .allowOnce)
            await broker.answer(id: request.id, .allowForSession)
        }
        #expect(result == .allowOnce)
        #expect(await broker.decision(for: request) == .deny)
        #expect(await !broker.isPreapproved(card()))

        let cancelled = card()
        let ready = AsyncStream<Void>.makeStream()
        let task = Task { await broker.decision(for: cancelled) { ready.continuation.yield(()) } }
        for await _ in ready.stream { break }
        task.cancel()
        #expect(await task.value == .deny)
        await broker.answer(id: cancelled.id, .allowForSession)
        #expect(await !broker.isPreapproved(card()))
    }

    @Test func exactScopeAndRevocationOfConcurrentCards() async {
        let broker = ConsentBroker(wallTime: { date })
        let allowed = card()
        let answer = await broker.decision(for: allowed) {
            await broker.answer(id: allowed.id, .allowForSession)
        }
        #expect(answer == .allowForSession)
        #expect(await broker.isPreapproved(card()))
        #expect(await !broker.isPreapproved(card(screen: true)))
        #expect(await !broker.isPreapproved(card(risk: .t2Sensitive)))
        #expect(await !broker.isPreapproved(card(scope: nil)))

        let ready = AsyncStream<Void>.makeStream()
        let requests = [card(scope: "A"), card(scope: "B")]
        let tasks = requests.map { request in
            Task { await broker.decision(for: request) { ready.continuation.yield(()) } }
        }
        for await _ in ready.stream.prefix(2) {}
        await broker.revokeSessionGrants()
        for task in tasks { #expect(await task.value == .deny) }
        for request in requests { await broker.answer(id: request.id, .allowForSession) }
        #expect(await !broker.isPreapproved(card()))
        #expect(await !broker.isPreapproved(card(scope: "A")))
        #expect(await !broker.isWaiting)
    }
}
