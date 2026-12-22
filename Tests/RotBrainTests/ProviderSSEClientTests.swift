import RotCore
import RotPlatform
import Foundation
import Testing
@testable import RotBrain

// MARK: - Thread-Safe Mock URLProtocol for Deterministic SSE Tests

final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, [Data], TimeInterval)

    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var handlers: [String: Handler] = [:]
        func set(_ host: String, _ handler: @escaping Handler) { lock.lock(); handlers[host] = handler; lock.unlock() }
        func remove(_ host: String) { lock.lock(); handlers.removeValue(forKey: host); lock.unlock() }
        func get(_ host: String) -> Handler? { lock.lock(); defer { lock.unlock() }; return handlers[host] }
    }

    private static let registry = Registry()

    static func register(host: String, handler: @escaping Handler) {
        registry.set(host, handler)
    }

    static func clear(host: String) {
        registry.remove(host)
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var cancelled = false

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let handler = Self.registry.get(host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        do {
            let (response, chunks, delay) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                if cancelled { return }
                if delay > 0 {
                    Thread.sleep(forTimeInterval: delay)
                }
                if cancelled { return }
                client?.urlProtocol(self, didLoad: chunk)
            }
            if !cancelled {
                client?.urlProtocolDidFinishLoading(self)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        cancelled = true
    }
}

// A response with no EOF. Only cancellation can stop its transport.
private final class PendingSSE: URLProtocol, @unchecked Sendable {
    static let stopped = AsyncStream<Void>.makeStream()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didReceive: okSSEResponse(url: request.url!), cacheStoragePolicy: .notAllowed)
        let bytes = sseData(#"data: {"choices":[{"delta":{"content":"Hi 🚀"}}]}"#)
        for byte in bytes { client?.urlProtocol(self, didLoad: Data([byte])) }
    }
    override func stopLoading() { Self.stopped.continuation.yield(()) }
}

private func sseData(_ lines: String...) -> Data {
    Data((lines.joined(separator: "\n") + "\n\n").utf8)
}

private func okSSEResponse(url: URL) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
}

private func statusResponse(url: URL, code: Int) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
}

private func bodyData(of request: URLRequest) -> Data? {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(buffer, count: count)
    }
    return data
}

// MARK: - Provider SSE Streaming Tests

@Suite("Provider SSE Clients", .serialized)
struct ProviderSSEClientTests {
    @Test func geminiStreamsTextSkipsThoughtParsesToolAndCitation() async throws {
        let host = "mock-gemini.test"
        let captured = RequestCapture()
        MockURLProtocol.register(host: host) { req in
            captured.set(req)
            let url = req.url!
            let chunks = [
                sseData(#"data: {"candidates":[{"content":{"parts":[{"text":"internal thought","thought":true}]}}]}"#),
                sseData(#"data: {"candidates":[{"content":{"parts":[{"text":"Hello "}]}}]}"#),
                sseData(#"data: {"candidates":[{"content":{"parts":[{"text":"world"}]},"groundingMetadata":{"groundingChunks":[{"web":{"uri":"https://example.com/doc","title":"Example Doc"}}]}}]}"#),
                sseData(#"data: {"candidates":[{"content":{"parts":[{"functionCall":{"id":"fc1","name":"point_on_screen","args":{"spoken_answer":"Right there.","targets":[{"label":"Save","reasoning_hint":"bottom right","coord":[820,910],"confidence":0.94}]}}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":120,"candidatesTokenCount":45}}"#)
            ]
            return (okSSEResponse(url: url), chunks, 0)
        }
        defer { MockURLProtocol.clear(host: host) }

        let client = GeminiClient(
            session: MockURLProtocol.makeSession(),
            defaultEndpointBase: "https://\(host)/v1beta/models"
        )
        let req = BrainProviderRequest(
            turnId: TurnID(rawValue: "t-gem-1"),
            modelId: "gemini-helium",
            systemPrompt: "Be concise.",
            messages: [BrainMessage(role: .user, text: "Where is Save?")],
            thinkingLevel: .minimal,
            enableWebSearch: true
        )

        var chunks: [BrainStreamChunk] = []
        for try await chunk in client.stream(req, apiKey: "test-gemini-key") {
            chunks.append(chunk)
        }

        // Key must be in header, NEVER in URL query string!
        let seen = try #require(captured.get())
        #expect(seen.value(forHTTPHeaderField: "x-goog-api-key") == "test-gemini-key")
        #expect(!(seen.url?.absoluteString.contains("test-gemini-key") ?? true))

        // Thought budget 0 verified for minimal thinking.
        let sentJSON = try #require(bodyData(of: seen).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let genCfg = try #require(sentJSON["generationConfig"] as? [String: Any])
        #expect((genCfg["thinkingConfig"] as? [String: Any])?["thinkingBudget"] as? Int == 0)

        let texts = chunks.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }
        #expect(texts == ["Hello ", "world"])
        #expect(chunks.contains(where: { if case .citation(let c) = $0 { c.url == "https://example.com/doc" } else { false } }))
        #expect(chunks.contains(where: { if case .toolCall(let tc) = $0 { tc.name == "point_on_screen" } else { false } }))
        #expect(chunks.contains(where: { if case .usage(let u) = $0 { u.inputTokens == 120 && u.outputTokens == 45 } else { false } }))
    }

    @Test func anthropicStreamsTextAccumulatesToolJSONAndSetsCacheHeaders() async throws {
        let host = "mock-anthropic.test"
        let captured = RequestCapture()
        MockURLProtocol.register(host: host) { req in
            captured.set(req)
            let url = req.url!
            let chunks = [
                sseData("event: message_start", #"data: {"type":"message_start","message":{"usage":{"input_tokens":200}}}"#),
                sseData("event: content_block_start", #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#),
                sseData("event: content_block_delta", #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Checking..."}}"#),
                sseData("event: content_block_stop", #"data: {"type":"content_block_stop","index":0}"#),
                sseData("event: content_block_start", #"data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"web_research","input":{}}}"#),
                sseData("event: content_block_delta", #"data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"spoken_intro\":\"Building\","}}"#),
                sseData("event: content_block_delta", #"data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\"query\":\"Oil Rig\"}"}}"#),
                sseData("event: content_block_stop", #"data: {"type":"content_block_stop","index":1}"#),
                sseData("event: message_delta", #"data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":80}}"#),
                sseData("event: message_stop", #"data: {"type":"message_stop"}"#)
            ]
            return (okSSEResponse(url: url), chunks, 0)
        }
        defer { MockURLProtocol.clear(host: host) }

        let client = AnthropicClient(
            session: MockURLProtocol.makeSession(),
            defaultEndpoint: "https://\(host)/v1/messages"
        )
        let req = BrainProviderRequest(
            turnId: TurnID(rawValue: "t-ant-1"),
            modelId: "claude-haiku-5-5",
            systemPrompt: "System prompt",
            messages: [BrainMessage(role: .user, text: "Look up oil rigs")],
            tools: ToolRouter.toolDefinitions(screenAttached: false, coordFormat: .xyPx)
        )

        var chunks: [BrainStreamChunk] = []
        for try await chunk in client.stream(req, apiKey: "sk-ant-test-key-12345") {
            chunks.append(chunk)
        }

        let seen = try #require(captured.get())
        #expect(seen.value(forHTTPHeaderField: "x-api-key") == "sk-ant-test-key-12345")
        let body = try #require(bodyData(of: seen).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let sysBlocks = try #require(body["system"] as? [[String: Any]])
        #expect((sysBlocks.first?["cache_control"] as? [String: Any])?["type"] as? String == "ephemeral")

        #expect(chunks.contains(where: { if case .textDelta("Checking...") = $0 { true } else { false } }))
        let tool = chunks.compactMap { if case .toolCall(let tc) = $0 { tc } else { nil } }.first
        #expect(tool?.name == "web_research")
        #expect(tool?.parsedArguments.objectValue?["query"]?.stringValue == "Oil Rig")
        #expect(chunks.contains(where: { if case .usage(let u) = $0 { u.inputTokens == 200 && u.outputTokens == 80 } else { false } }))
    }

    @Test func openAIResponsesStreamsEnforcesStoreFalseAndOpenRouterChatCompletes() async throws {
        let oaHost = "mock-openai.test"
        let capturedOA = RequestCapture()
        MockURLProtocol.register(host: oaHost) { req in
            capturedOA.set(req)
            let url = req.url!
            let chunks = [
                sseData("event: response.output_text.delta", #"data: {"type":"response.output_text.delta","delta":"Fast "}"#),
                sseData("event: response.output_text.delta", #"data: {"type":"response.output_text.delta","delta":"reply"}"#),
                sseData("event: response.output_item.added", #"data: {"type":"response.output_item.added","item":{"type":"function_call","id":"item_1","call_id":"call_1","name":"answer_text","arguments":""}}"#),
                sseData("event: response.function_call_arguments.delta", #"data: {"type":"response.function_call_arguments.delta","item_id":"item_1","delta":"{\"answer\":\"Hi\"}"}"#),
                sseData("event: response.output_item.done", #"data: {"type":"response.output_item.done","item":{"type":"function_call","id":"item_1","call_id":"call_1","name":"answer_text","arguments":"{\"answer\":\"Hi\"}"}}"#),
                sseData("event: response.output_text.annotation.added", #"data: {"type":"response.output_text.annotation.added","annotation":{"type":"url_citation","url":"https://openai.com/docs","title":"Docs"}}"#),
                sseData("event: response.completed", #"data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":50,"output_tokens":20}}}"#)
            ]
            return (okSSEResponse(url: url), chunks, 0)
        }
        defer { MockURLProtocol.clear(host: oaHost) }

        let oaClient = OpenAICompatClient(
            provider: .openAI,
            wireFormat: .responsesAPI,
            defaultEndpoint: "https://\(oaHost)/v1/responses",
            defaultModelId: ProviderDefaults.openAIVision,
            session: MockURLProtocol.makeSession()
        )
        let oaReq = BrainProviderRequest(
            turnId: TurnID(rawValue: "t-oa-1"),
            modelId: ProviderDefaults.openAIVision,
            systemPrompt: "Sys",
            messages: [BrainMessage(role: .user, text: "Ping")],
            storeDisabled: true
        )
        var oaChunks: [BrainStreamChunk] = []
        for try await chunk in oaClient.stream(oaReq, apiKey: "sk-proj-testkey123456") {
            oaChunks.append(chunk)
        }
        let body = try #require(capturedOA.get().flatMap(bodyData(of:)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(body["store"] as? Bool == false)
        #expect(oaChunks.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined() == "Fast reply")
        #expect(oaChunks.contains(where: { if case .toolCall(let tc) = $0 { tc.name == "answer_text" } else { false } }))
        #expect(oaChunks.contains(where: { if case .citation(let c) = $0 { c.url == "https://openai.com/docs" } else { false } }))

        // OpenRouter Chat Completions SSE
        let orHost = "mock-openrouter.test"
        MockURLProtocol.register(host: orHost) { req in
            let url = req.url!
            let chunks = [
                sseData(#"data: {"choices":[{"delta":{"content":"Router "}}]}"#),
                sseData(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"answer_text","arguments":"{\"ans"}}]}}]}"#),
                sseData(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"wer\":\"ok\"}"}}]},"finish_reason":"tool_calls"}]}"#),
                sseData(#"data: {"usage":{"prompt_tokens":33,"completion_tokens":12},"choices":[]}"#),
                sseData("data: [DONE]")
            ]
            return (okSSEResponse(url: url), chunks, 0)
        }
        defer { MockURLProtocol.clear(host: orHost) }

        let orClient = OpenAICompatClient(
            provider: .openRouter,
            wireFormat: .chatCompletions,
            defaultEndpoint: "https://\(orHost)/api/v1/chat/completions",
            defaultModelId: ProviderDefaults.openRouterFast,
            session: MockURLProtocol.makeSession()
        )
        var orChunks: [BrainStreamChunk] = []
        for try await chunk in orClient.stream(oaReq, apiKey: "sk-or-test-key-123456") {
            orChunks.append(chunk)
        }
        #expect(orChunks.contains(where: { if case .textDelta("Router ") = $0 { true } else { false } }))
        let orTool = orChunks.compactMap { if case .toolCall(let tc) = $0 { tc } else { nil } }.first
        #expect(orTool?.parsedArguments.objectValue?["answer"]?.stringValue == "ok")
        #expect(orChunks.contains(where: { if case .usage(let u) = $0 { u.inputTokens == 33 && u.outputTokens == 12 } else { false } }))
    }

    @Test func httpErrorsMapCleanlyAndRejectPlaintextExternalHTTP() async throws {
        #expect(throws: AppError.self) {
            _ = try HTTPTransport.validateEndpointURL("http://api.example.com/v1/chat/completions")
        }
        _ = try HTTPTransport.validateEndpointURL("http://127.0.0.1:8080/v1/chat/completions", allowLoopbackHTTP: true)

        let host = "mock-err.test"
        MockURLProtocol.register(host: host) { req in
            (statusResponse(url: req.url!, code: 401), [Data(#"{"error":"bad Bearer sk-secret-1234567890123456"}"#.utf8)], 0)
        }
        defer { MockURLProtocol.clear(host: host) }

        let client = OpenAICompatClient(
            provider: .groq,
            wireFormat: .chatCompletions,
            defaultEndpoint: "https://\(host)/v1/chat/completions",
            defaultModelId: ProviderDefaults.groqFast,
            session: MockURLProtocol.makeSession()
        )
        do {
            for try await _ in client.stream(
                BrainProviderRequest(turnId: .new(), modelId: "", systemPrompt: "", messages: [BrainMessage(role: .user, text: "hi")]),
                apiKey: "gsk_test_12345"
            ) {}
            Issue.record("Expected providerAuthFailed")
        } catch let error as AppError {
            #expect(error.code == .providerAuthFailed)
            #expect(!(error.technicalDetail?.contains("sk-secret-1234567890123456") ?? false))
        }
    }

    @Test func coordinateNormalizerHandlesAllFormats() {
        // Gemini [y, x] 0..1000
        let g = CoordinateNormalizer.normalizePoint([250, 750], format: .yx1000)
        #expect(g?.x == 0.75 && g?.y == 0.25)

        // Qwen [x, y] 0..1000
        let q = CoordinateNormalizer.normalizePoint([750, 250], format: .xy1000)
        #expect(q?.x == 0.75 && q?.y == 0.25)

        // Claude pixel coordinates
        let c = CoordinateNormalizer.normalizePoint([640, 180], format: .xyPx, imageSize: PixelSize(width: 1280, height: 720))
        #expect(c?.x == 0.5 && c?.y == 0.25)

        // Out of bounds returns nil (never silently wraps)
        #expect(CoordinateNormalizer.normalizePoint([1200, 500], format: .xy1000) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func sseStreamCancelsMidFlightUnder100msAndPreservesUTF8() async throws {
        let host = "mock-cancel.test"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PendingSSE.self]
        config.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = OpenAICompatClient(
            provider: .openRouter,
            wireFormat: .chatCompletions,
            defaultEndpoint: "https://\(host)/api/v1/chat/completions",
            defaultModelId: ProviderDefaults.openRouterFast,
            session: session
        )
        let stream = client.stream(
            BrainProviderRequest(turnId: .new(), modelId: "", systemPrompt: "", messages: [BrainMessage(role: .user, text: "Go")]),
            apiKey: "sk-or-test"
        )
        let first = AsyncStream<String>.makeStream()
        let reader = Task {
            defer { first.continuation.finish() }
            var texts: [String] = []
            for try await chunk in stream {
                if case .textDelta(let text) = chunk {
                    texts.append(text)
                    first.continuation.yield(text)
                }
            }
            return texts
        }
        defer { reader.cancel() }
        let value = await first.stream.first { _ in true }
        try #require(value == "Hi 🚀")
        let start = ContinuousClock.now
        reader.cancel()
        let texts = try await reader.value
        for await _ in PendingSSE.stopped.stream { break }
        #expect(start.duration(to: .now) < .milliseconds(100))
        #expect(texts == ["Hi 🚀"])
    }
}

private final class RequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?
    func set(_ req: URLRequest) { lock.lock(); request = req; lock.unlock() }
    func get() -> URLRequest? { lock.lock(); defer { lock.unlock() }; return request }
}

extension ProviderSSEClientTests {
    @Test(arguments: ["upstream", "malformed", "badUnicode", "oversize", "unfinished", "blocked"])
    func geminiRefusesStreamFailures(_ scenario: String) async throws {
        let host = "failure-\(scenario.lowercased()).test"
        let payload: Data = switch scenario {
        case "upstream": sseData(#"data: {"error":{"code":429,"message":"private-marker"}}"#)
        case "unfinished": sseData(#"data: {"candidates":[{"content":{"parts":[{"functionCall":{"name":"answer_text","args":{"answer":"premature"}}}]}}]}"#)
        case "blocked": sseData(#"data: {"candidates":[{"finishReason":"MAX_TOKENS"}]}"#)
        case "malformed": sseData("data: {")
        case "badUnicode": Data("data: {\"ignored\":\"".utf8) + Data([0xF0, 0x9F]) + Data("\"}\n\n".utf8)
        default: Data("data: ".utf8) + Data(repeating: 65, count: 1_048_577)
        }
        MockURLProtocol.register(host: host) { req in (okSSEResponse(url: req.url!), [payload], 0) }
        defer { MockURLProtocol.clear(host: host) }
        let client = GeminiClient(session: MockURLProtocol.makeSession(), defaultEndpointBase: "https://\(host)/v1beta/models")
        let req = BrainProviderRequest(turnId: .new(), modelId: ProviderDefaults.geminiDefault, systemPrompt: "",
                                       messages: [BrainMessage(role: .user, text: "Question")])
        do {
            for try await chunk in client.stream(req, apiKey: "fake") {
                if case .toolCall = chunk { Issue.record("Released unfinished tool") }
            }
            Issue.record("Stream ended as success")
        } catch let error as AppError {
            #expect(error.code == (scenario == "upstream" ? .providerRateLimited : .providerUnavailable))
            #expect(!error.userMessage.contains("private-marker"))
        }
    }
}
