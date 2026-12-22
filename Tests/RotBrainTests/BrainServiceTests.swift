import RotCore
import RotPlatform
import Foundation
import Testing
@testable import RotBrain

// MARK: - Fake Provider for BrainService Orchestration Tests

private struct FakeProviderClient: BrainProviderClient {
    let provider: ProviderKind
    let defaultCoordFormat: CoordFormat
    let handler: @Sendable (BrainProviderRequest, String?) -> AsyncThrowingStream<BrainStreamChunk, Error>

    func stream(_ request: BrainProviderRequest, apiKey: String?) -> AsyncThrowingStream<BrainStreamChunk, Error> {
        handler(request, apiKey)
    }
}

private actor FakeLocalSidecarTransport: LocalSidecarTransport {
    var lastRequestJSON: Data?
    var cancelledTargetIds: [String] = []
    var unloadCalled = false
    var ensureCalled = false
    let frames: [Data]
    let holdOpen: Bool
    let version: Int

    init(frames: [Data], holdOpen: Bool = false, version: Int = 1) {
        self.version = version
        self.frames = frames
        self.holdOpen = holdOpen
    }

    func ensureRunning() async throws { ensureCalled = true }

    nonisolated func sendStream(requestJSONLine: Data, requestId: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                if let request = try? JSONSerialization.jsonObject(with: requestJSONLine) as? [String: Any],
                   request["op"] as? String == "health" {
                    let caps: [String: Any] = ["version": self.version, "roles": ["fast"], "models": [ProviderDefaults.localMLXRecommended4B],
                        "max_tokens": 2048, "max_prompt_tokens": 12288, "max_text_chars": 100000,
                        "max_image_bytes": 12582912, "max_messages": 32, "max_in_flight": 2]
                    let health: [String: Any] = ["id": requestId, "type": "health", "capabilities": caps]
                    continuation.yield(try! JSONSerialization.data(withJSONObject: health))
                    continuation.finish()
                    return
                }
                await self.record(requestJSONLine)
                for frame in self.frames {
                    let bound = String(decoding: frame, as: UTF8.self).replacingOccurrences(of: "t1", with: requestId)
                    continuation.yield(Data(bound.utf8))
                }
                if !self.holdOpen { continuation.finish() }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func record(_ data: Data) { lastRequestJSON = data }

    func sendCancel(targetId: String) async { cancelledTargetIds.append(targetId) }
    func unload() async { unloadCalled = true }
}

private func collectUntilTerminal(
    stream: AsyncStream<EventEnvelope>,
    turnId: TurnID
) async -> [RotEvent] {
    var collected: [RotEvent] = []
    for await env in stream {
        guard env.turnId == turnId else { continue }
        collected.append(env.event)
        switch env.event {
        case .turnEnd, .turnError, .turnCancelled:
            return collected
        default:
            continue
        }
    }
    return collected
}

private actor TestCounter {
    var value = 0
    func increment() { value += 1 }
}

// MARK: - BrainService, Router, Privacy, Failover & Cancellation Tests

@Suite("BrainService & ToolRouter", .serialized)
struct BrainServiceTests {
    @Test func cloudFastNeverReplaysToASecondCloud() async throws {
        let bus = EventBus()
        let secrets = InMemorySecretStore(seed: ["api.gemini": "g-key-secret-123456", "api.anthropic": "sk-ant-secret-123456"])
        let configs = [
            ProviderConfig(id: "g", provider: .gemini, modelId: ProviderDefaults.geminiDefault, priority: 1),
            ProviderConfig(id: "a", provider: .anthropic, modelId: ProviderDefaults.anthropicFast, priority: 2)
        ]

        // A failure before first output must still respect the selected destination.
        let geminiFailPre = FakeProviderClient(provider: .gemini, defaultCoordFormat: .yx1000) { _, _ in
            AsyncThrowingStream { c in
                c.finish(throwing: AppError(code: .providerRateLimited, userMessage: "429", retryable: true))
            }
        }
        let anthropicOK = FakeProviderClient(provider: .anthropic, defaultCoordFormat: .xyPx) { _, _ in
            AsyncThrowingStream { c in
                c.yield(.textDelta("Fallback worked"))
                c.yield(.done(finishReason: "stop"))
                c.finish()
            }
        }
        let service1 = BrainService(
            eventBus: bus,
            secretStore: secrets,
            configurations: configs,
            clients: [.gemini: geminiFailPre, .anthropic: anthropicOK]
        )
        let sub1 = await bus.subscribe(sessionId: "s1")
        let t1 = try await service1.submitTurn(BrainTurnRequest(sessionId: "s1", prompt: "Hi", screenContext: .off, privacyMode: .cloudFast))
        let events1 = await collectUntilTerminal(stream: sub1, turnId: t1)
        #expect(events1.contains(where: { if case .turnError(let e) = $0 { e.code == .providerRateLimited } else { false } }))

        // Case 2: Primary emits token THEN fails -> MUST NOT replay on fallback!
        let fallbackCalled = TestCounter()
        let geminiFailMid = FakeProviderClient(provider: .gemini, defaultCoordFormat: .yx1000) { _, _ in
            AsyncThrowingStream { c in
                c.yield(.textDelta("Partial"))
                c.finish(throwing: AppError(code: .providerUnavailable, userMessage: "Mid-stream drop", retryable: true))
            }
        }
        let anthropicNever = FakeProviderClient(provider: .anthropic, defaultCoordFormat: .xyPx) { _, _ in
            AsyncThrowingStream { c in
                Task { await fallbackCalled.increment() }
                c.yield(.textDelta("Should NOT run"))
                c.finish()
            }
        }
        let service2 = BrainService(
            eventBus: bus,
            secretStore: secrets,
            configurations: configs,
            clients: [.gemini: geminiFailMid, .anthropic: anthropicNever]
        )
        let sub2 = await bus.subscribe(sessionId: "s2")
        let t2 = try await service2.submitTurn(BrainTurnRequest(sessionId: "s2", prompt: "Hi", screenContext: .off, privacyMode: .cloudFast))
        let events2 = await collectUntilTerminal(stream: sub2, turnId: t2)
        #expect(events2.contains(where: { if case .turnError(let e) = $0 { e.code == .providerUnavailable } else { false } }))
        #expect(await fallbackCalled.value == 0)
    }

    @Test func aThreeDRequestIsAnsweredInTextAndGeminiPointingIsAnswerFirst() async throws {
        let bus = EventBus()
        let secrets = InMemorySecretStore(seed: ["api.gemini": "g-key-secret-123456"])
        let configs = [ProviderConfig(id: "g", provider: .gemini, modelId: ProviderDefaults.geminiDefault, priority: 1)]

        // 1. A 3D request reaches the model as written, with no tool that could draw it, and comes back as words.
        let oilRigClient = FakeProviderClient(provider: .gemini, defaultCoordFormat: .yx1000) { req, _ in
            #expect(req.tools.contains(where: { $0.name == "answer_text" }))
            #expect(!req.tools.contains(where: { ["render_3d_scene", "explain_2d_interactive"].contains($0.name) }))
            #expect(req.messages.last?.text.contains("Draw a 3D diagram of an oil rig") == true)
            return AsyncThrowingStream<BrainStreamChunk, Error> { c in
                let draft = ToolCallDraft.make(
                    callId: "c3d",
                    name: "answer_text",
                    argumentsJSON: #"{"answer":"A rig drills through a blowout preventer.","follow_ups":[{"label":"Zoom blowout preventer","prompt":"Explain the BOP"}]}"#
                )
                c.yield(.toolCall(draft))
                c.yield(.done(finishReason: "tool_calls"))
                c.finish()
            }
        }
        let service = BrainService(eventBus: bus, secretStore: secrets, configurations: configs, clients: [.gemini: oilRigClient])
        let sub = await bus.subscribe(sessionId: "rig")
        let turn = try await service.submitTurn(BrainTurnRequest(
            sessionId: "rig",
            prompt: "Draw a 3D diagram of an oil rig and explain how it works",
            screenContext: .off,
            privacyMode: .cloudFast
        ))
        let events = await collectUntilTerminal(stream: sub, turnId: turn)
        let chips = events.compactMap { if case .followups(let f) = $0 { f } else { nil } }.first
        #expect(chips?.first?.label == "Zoom blowout preventer")
        #expect(events.contains(where: { if case .turnEnd(let e) = $0 { e.finalText == "A rig drills through a blowout preventer." } else { false } }))

        // 2. Answer-first Gemini [y, x] 0..1000 -> canonical (x, y) [0,1]
        let pointClient = FakeProviderClient(provider: .gemini, defaultCoordFormat: .yx1000) { req, _ in
            #expect(req.tools.contains(where: { $0.name == "point_on_screen" }))
            return AsyncThrowingStream<BrainStreamChunk, Error> { c in
                let draft = ToolCallDraft.make(
                    callId: "cp",
                    name: "point_on_screen",
                    argumentsJSON: #"{"spoken_answer":"Black's queen is on d8.","targets":[{"label":"d8","reasoning_hint":"row 8 col d","coord":[120,465],"confidence":0.97}]}"#
                )
                c.yield(.toolCall(draft))
                c.yield(.done(finishReason: "tool_calls"))
                c.finish()
            }
        }
        let pService = BrainService(eventBus: bus, secretStore: secrets, configurations: configs, clients: [.gemini: pointClient])
        let pSub = await bus.subscribe(sessionId: "chess")
        let env = CaptureEnvelope(displayId: 42, logicalFrameCG: .init(x: 0, y: 0, width: 1440, height: 900), capturePixels: PixelSize(width: 2880, height: 1800)!, backingScaleFactor: 2.0)
        let pTurn = try await pService.submitTurn(BrainTurnRequest(
            sessionId: "chess",
            prompt: "Where is Black's queen?",
            screenContext: .current,
            privacyMode: .cloudFast,
            frameEnvelope: env,
            imageData: Data([0xFF, 0xD8, 0xFF]),
            imageMimeType: "image/jpeg"
        ))
        let pEvents = await collectUntilTerminal(stream: pSub, turnId: pTurn)
        let mark = pEvents.compactMap { if case .drawMark(let m) = $0 { m } else { nil } }.first
        #expect(mark?.displayId == 42)
        #expect(abs((mark?.anchor.x ?? -1) - 0.465) < 0.001)
        #expect(abs((mark?.anchor.y ?? -1) - 0.120) < 0.001)
    }

    @Test func screenContextOffStripsImageAndOmitsPointingTools() async throws {
        let bus = EventBus()
        let secrets = InMemorySecretStore(seed: ["api.gemini": "g-key-secret-123456"])
        let configs = [ProviderConfig(id: "g", provider: .gemini, modelId: ProviderDefaults.geminiDefault, priority: 1)]

        let guardClient = FakeProviderClient(provider: .gemini, defaultCoordFormat: .yx1000) { req, _ in
            #expect(req.messages.allSatisfy { $0.imageData == nil })
            #expect(!req.tools.contains(where: { $0.name == "point_on_screen" }))
            #expect(!req.tools.contains(where: { $0.name == "annotate_overlay" }))
            return AsyncThrowingStream<BrainStreamChunk, Error> { c in
                // Even if a misbehaving model emits point_on_screen, decoder rejects it!
                c.yield(.toolCall(ToolCallDraft.make(
                    callId: "bad",
                    name: "point_on_screen",
                    argumentsJSON: #"{"spoken_answer":"hallucinated","targets":[{"label":"x","reasoning_hint":"fake","coord":[500,500]}]}"#
                )))
                c.yield(.done(finishReason: "tool_calls"))
                c.finish()
            }
        }
        let service = BrainService(eventBus: bus, secretStore: secrets, configurations: configs, clients: [.gemini: guardClient])
        let sub = await bus.subscribe(sessionId: "off")
        let turn = try await service.submitTurn(BrainTurnRequest(
            sessionId: "off",
            prompt: "Point to Save",
            screenContext: .off,
            privacyMode: .cloudFast,
            imageData: Data([1, 2, 3])
        ))
        let events = await collectUntilTerminal(stream: sub, turnId: turn)
        #expect(!events.contains(where: { if case .drawMark = $0 { true } else { false } }))
        #expect(events.contains(where: { if case .toolResult(let r) = $0 { !r.ok && r.summary == "screen_context_off" } else { false } }))
    }

    @Test func localOnlyBlocksCloudAndPerTurnConfirmRespectsDeny() async throws {
        let bus = EventBus()
        let secrets = InMemorySecretStore(seed: ["api.gemini": "g-key-secret-123456"])
        let configs = [ProviderConfig(id: "g", provider: .gemini, modelId: ProviderDefaults.geminiDefault, priority: 1)]
        let cloudHits = TestCounter()

        let cloudClient = FakeProviderClient(provider: .gemini, defaultCoordFormat: .yx1000) { _, _ in
            AsyncThrowingStream { c in
                Task { await cloudHits.increment() }
                c.yield(.textDelta("LEAK"))
                c.finish()
            }
        }

        // Local Only -> ZERO cloud hits, explicit error.
        let localService = BrainService(eventBus: bus, secretStore: secrets, configurations: configs, clients: [.gemini: cloudClient])
        let subL = await bus.subscribe(sessionId: "local")
        let tL = try await localService.submitTurn(BrainTurnRequest(sessionId: "local", prompt: "Secret", screenContext: .off, privacyMode: .localOnly))
        let eventsL = await collectUntilTerminal(stream: subL, turnId: tL)
        #expect(eventsL.contains(where: { if case .turnError(let e) = $0 { e.code == .noProviderConfigured } else { false } }))

        // Per-turn confirm denied -> ZERO cloud hits, explicit consentDenied.
        let confirmService = BrainService(
            eventBus: bus,
            secretStore: secrets,
            configurations: configs,
            clients: [.gemini: cloudClient],
            consentHandler: { _, present in await present(); return .deny }
        )
        let subC = await bus.subscribe(sessionId: "confirm")
        let tC = try await confirmService.submitTurn(BrainTurnRequest(sessionId: "confirm", prompt: "Ask", screenContext: .off, privacyMode: .perTurnConfirm))
        let eventsC = await collectUntilTerminal(stream: subC, turnId: tC)
        #expect(eventsC.contains(where: { if case .consentRequest = $0 { true } else { false } }))
        #expect(eventsC.contains(where: { if case .turnError(let e) = $0 { e.code == .consentDenied } else { false } }))
        #expect(await cloudHits.value == 0)
    }

    @Test(.timeLimit(.minutes(1))) func midStreamCancellationCompletesUnder50ms() async throws {
        let bus = EventBus()
        let secrets = InMemorySecretStore(seed: ["api.gemini": "g-key-secret-123456"])
        let configs = [ProviderConfig(id: "g", provider: .gemini, modelId: ProviderDefaults.geminiDefault, priority: 1)]

        let pending = AsyncThrowingStream<BrainStreamChunk, Error>.makeStream()
        let slowClient = FakeProviderClient(provider: .gemini, defaultCoordFormat: .yx1000) { _, _ in
            pending.continuation.yield(.textDelta("First"))
            return pending.stream
        }
        let service = BrainService(eventBus: bus, secretStore: secrets, configurations: configs, clients: [.gemini: slowClient])
        let sub = await bus.subscribe(sessionId: "cancel")
        let turn = try await service.submitTurn(BrainTurnRequest(sessionId: "cancel", prompt: "Long essay", screenContext: .off, privacyMode: .cloudFast))
        let first = await sub.first { if case .textDelta = $0.event { true } else { false } }
        try #require(first?.turnId == turn)

        let start = ContinuousClock.now
        await service.cancel(turnId: turn)
        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
        #expect(ms < 50.0)

        pending.continuation.yield(.textDelta("Too late"))
        pending.continuation.finish()
        let events = await collectUntilTerminal(stream: sub, turnId: turn)
        #expect(!events.contains { if case .textDelta = $0 { true } else { false } })
        #expect(events.contains(where: { if case .turnCancelled = $0 { true } else { false } }))
    }

    @Test func tier0HandlesSlashOverrides() {
        let local = ToolRouter.evaluateTier0(prompt: "/local summarize this")
        #expect(local.cleanedPrompt == "summarize this" && local.role == .localFallback && local.forcedLocalOnly)
        // Ordinary words are questions for the model, not commands.
        for words in ["next", "pause!", "/3d offshore oil rig"] {
            let plain = ToolRouter.evaluateTier0(prompt: words)
            #expect(plain.cleanedPrompt == words && plain.role == .fast && !plain.forcedLocalOnly && !plain.driveRequested)
        }
    }

    @Test func secretStoreValueNeverLeaksIntoEventsOrDiagnostics() async throws {
        let secret = "sk-super-secret-value-999999999"
        let bus = EventBus()
        let secrets = InMemorySecretStore(seed: ["api.openai": secret])
        let configs = [ProviderConfig(id: "o", provider: .openAI, modelId: ProviderDefaults.openAIFast, priority: 1)]
        let leakyErrorClient = FakeProviderClient(provider: .openAI, defaultCoordFormat: .xyPx) { _, _ in
            AsyncThrowingStream { c in
                c.finish(throwing: AppError(code: .providerAuthFailed, userMessage: "Auth failed Bearer \(secret)", technicalDetail: "api_key=\(secret)"))
            }
        }
        let service = BrainService(eventBus: bus, secretStore: secrets, configurations: configs, clients: [.openAI: leakyErrorClient])
        let sub = await bus.subscribe(sessionId: "sec")
        let turn = try await service.submitTurn(BrainTurnRequest(sessionId: "sec", prompt: "test", screenContext: .off, privacyMode: .cloudFast))
        let events = await collectUntilTerminal(stream: sub, turnId: turn)
        let err = events.compactMap { if case .turnError(let e) = $0 { e } else { nil } }.first
        #expect(err != nil)
        #expect(!(err?.userMessage.contains(secret) ?? true))
        #expect(!(err?.technicalDetail?.contains(secret) ?? true))
        let logs = DiagnosticLogger.snapshot()
        #expect(logs.allSatisfy { !($0.detail?.contains(secret) ?? false) })
    }

    @Test(.timeLimit(.minutes(1))) func localMLXSidecarStreamsTokensAndSendsCooperativeCancel() async throws {
        let frames = [
            Data(#"{"id":"t1","type":"token","text":"On "}"#.utf8),
            Data(#"{"id":"t1","type":"token","text":"device"}"#.utf8),
            Data(#"{"id":"t1","type":"done","input_tokens":10,"output_tokens":2}"#.utf8)
        ]
        let transport = FakeLocalSidecarTransport(frames: frames)
        let client = LocalMLXSidecarClient(transport: transport)
        let req = BrainProviderRequest(
            turnId: TurnID(rawValue: "t1"),
            modelId: ProviderDefaults.localMLXRecommended4B,
            systemPrompt: "Sys",
            messages: [BrainMessage(role: .user, text: "Hello")],
            maxOutputTokens: 256
        )
        var out: [BrainStreamChunk] = []
        for try await chunk in client.stream(req) {
            out.append(chunk)
        }
        #expect(out.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined() == "On device")
        #expect(await transport.ensureCalled == true)
        let sent = try #require(await transport.lastRequestJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(sent["op"] as? String == "generate")
        #expect(sent["stream"] as? Bool == true)

        for try await _ in client.stream(req) {}
        let second = try #require(await transport.lastRequestJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(sent["id"] as? String != second["id"] as? String)
        #expect(sent["id"] as? String != "t1")
        // Cooperative cancel on slow transport
        let slowTransport = FakeLocalSidecarTransport(frames: [frames[0]], holdOpen: true)
        let slowClient = LocalMLXSidecarClient(transport: slowTransport)
        let stream = slowClient.stream(BrainProviderRequest(
            turnId: TurnID(rawValue: "t-cancel"),
            modelId: ProviderDefaults.localMLXRecommended4B,
            systemPrompt: "",
            messages: [BrainMessage(role: .user, text: "Slow")]
        ))
        let first = AsyncStream<Void>.makeStream()
        let reader = Task {
            defer { first.continuation.finish() }
            for try await chunk in stream {
                if case .textDelta = chunk { first.continuation.yield(()) }
            }
        }
        for await _ in first.stream { break }
        reader.cancel()
        _ = try? await reader.value
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await slowTransport.cancelledTargetIds.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        let slow = try #require(await slowTransport.lastRequestJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let operation = try #require(slow["id"] as? String)
        #expect(operation != "t-cancel")
        #expect(await slowTransport.cancelledTargetIds == [operation])
        #expect(await transport.cancelledTargetIds.isEmpty)
    }
}

extension BrainServiceTests {
    @Test(arguments: ["empty", "wrapped", "cancel", "truncated", "good", "late"])
    func exactlyOneTerminal(_ mode: String) async throws {
        let bus = EventBus()
        let client = FakeProviderClient(provider: .gemini, defaultCoordFormat: .xy01) { _, _ in
            AsyncThrowingStream { cont in
                switch mode {
                case "late":
                    Task {
                        try? await Task.sleep(for: .milliseconds(180))
                        cont.yield(.textDelta("Too late"))
                        cont.finish()
                    }
                    return
                case "wrapped": cont.finish(throwing: URLError(.cancelled))
                case "cancel": cont.finish(throwing: CancellationError())
                case "truncated": cont.yield(.toolCall(.make(callId: "id", name: "answer_text", argumentsJSON: "{")))
                case "good": cont.yield(.textDelta("Hello 世界"))
                default: break
                }
                cont.finish()
            }
        }
        let brain = BrainService(eventBus: bus, secretStore: InMemorySecretStore(seed: ["api.gemini":"fake"]),
                                 clients: [.gemini: client], turnBudget: .milliseconds(100))
        let events = await bus.subscribe()
        let request = BrainTurnRequest(sessionId: "s", prompt: "Explain", screenContext: .off, privacyMode: .cloudFast)
        _ = try await brain.submitTurn(request)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await bus.lastCriticalEvent(for: request.turnId) == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        if mode == "late" { try await Task.sleep(for: .milliseconds(130)) }
        await brain.cancel(turnId: request.turnId)
        await bus.finishAll()
        var terminal: [String] = []
        for await event in events {
            switch event.event {
            case .turnCancelled: terminal.append("cancelled")
            case .turnEnd: terminal.append("success")
            case .textDelta where mode == "late": Issue.record("Late text")
            case .turnError(let error):
                if mode == "late" { #expect(error.code == .timeout) }
                terminal.append(error.code == .cancelled ? "cancelled" : "failed")
            default: break
            }
        }
        #expect(terminal == [mode == "good" ? "success" : (["wrapped","cancel"].contains(mode) ? "cancelled" : "failed")])
    }
}

extension BrainServiceTests {
    @Test func oneShotDeadlineCoversSilentStream() async throws {
        let client = FakeProviderClient(provider: .gemini, defaultCoordFormat: .xy01) { req, _ in
            #expect(req.timeoutSeconds <= 0.1)
            return AsyncThrowingStream { cont in
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    cont.yield(.textDelta("Late answer"))
                    cont.finish()
                }
            }
        }
        let brain = BrainService(eventBus: EventBus(), secretStore: InMemorySecretStore(seed: ["api.gemini":"fake"]),
                                 clients: [.gemini: client])
        let start = ContinuousClock.now
        await #expect {
            try await brain.complete(role: .fast, privacyMode: .cloudFast, systemPrompt: "", text: "Question",
                                     timeoutSeconds: 0.1, tools: { _ in [] })
        } throws: { ($0 as? AppError)?.code == .timeout }
        #expect(start.duration(to: .now) < .milliseconds(350))
    }
}

extension BrainServiceTests {
    @Test func configuredEstimatesAreMainRequestOnly() throws {
        let cases: [(String, Double)] = [
            (ProviderDefaults.anthropicFast, 0.00045), (ProviderDefaults.openAIFast, 0.00045),
            (ProviderDefaults.geminiBudget, 0.00185), (ProviderDefaults.openAIVision, 0.0045),
            (ProviderDefaults.geminiDefault, 0.00675), (ProviderDefaults.openAISmart, 0.009),
            ("gpt-6.3-astra", 0.036)
        ]
        for (model, expected) in cases {
            let price = try #require(ProviderDefaults.pricing(for: model))
            #expect(abs(price.estimateUSD(inputTokens: 2000, outputTokens: 500) - expected) < 0.00000001)
        }
        #expect(ProviderDefaults.pricing(for: "unknown") == nil)
        let request = BrainProviderRequest(turnId: .new(), modelId: ProviderDefaults.geminiDefault, systemPrompt: "",
                                           messages: [], thinkingLevel: .low)
        let summary = request.report(UsagePayload(provider: .gemini, modelId: request.modelId,
                                                   inputTokens: 0, outputTokens: 0, estimatedCostUSD: 0))
        #expect(summary.reasoningSetting == "512 thinking tokens requested")
        #expect(summary.estimatedCostUSD == nil)
    }
}

extension BrainServiceTests {
    @Test(arguments: [2048, 2049, 4096, 12000])
    func localGenerationCap(_ tokens: Int) async throws {
        let request = BrainProviderRequest(turnId: .new(), modelId: "", systemPrompt: "",
            messages: [BrainMessage(role: .user, text: "Explain")], maxOutputTokens: tokens)
        if tokens == 2048 {
            let frame = try LocalMLXSidecarClient.encodeGenerateFrame(requestId: "id", request: request)
            let json = try #require(JSONSerialization.jsonObject(with: frame) as? [String: Any])
            #expect(json["max_tokens"] as? Int == tokens)
            return
        }
        let transport = FakeLocalSidecarTransport(frames: [])
        do {
            for try await _ in LocalMLXSidecarClient(transport: transport).stream(request) {}
            Issue.record("Oversized local request succeeded")
        } catch let error as AppError { #expect(error.code == .invalidInput) }
        #expect(await transport.ensureCalled == false)
        #expect(await transport.lastRequestJSON == nil)
    }
}

extension BrainServiceTests {
    @Test(arguments: ["wrong-id", "eof", "version", "oversize", "boundary"])
    func localContractRefusals(_ mode: String) async throws {
        let done = Data(#"{"id":"t1","type":"done"}"#.utf8)
        let frames = mode == "eof" ? [] : [mode == "wrong-id" ? Data(#"{"id":"other","type":"done"}"#.utf8) : done]
        let transport = FakeLocalSidecarTransport(frames: frames, version: mode == "version" ? 2 : 1)
        let text = String(repeating: "🧭", count: mode == "oversize" ? 99_998 : 99_997) + "<|"
        let request = BrainProviderRequest(turnId: .new(), modelId: ProviderDefaults.localMLXRecommended4B,
            systemPrompt: "", messages: [BrainMessage(role: .user, text: text)])
        do {
            for try await _ in LocalMLXSidecarClient(transport: transport).stream(request) {}
            #expect(mode == "boundary")
        } catch let error as AppError {
            #expect(mode != "boundary")
            if mode == "version" || mode == "oversize" {
                #expect(error.code == .invalidInput)
                #expect(await transport.lastRequestJSON == nil)
            }
        }
    }
}
