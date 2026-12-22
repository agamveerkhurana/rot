import RotCore
import Foundation

/// Direct Google Gemini REST SSE adapter (`streamGenerateContent?alt=sse`).
/// - API key passed strictly via `x-goog-api-key` header (never URL query string!).
/// - Native `0...1000` `[y, x]` spatial grounding (`CoordFormat.yx1000`).
/// - Built-in `thinkingConfig` control so interactive turns stay `<500ms` TTFT.
public final class GeminiClient: BrainProviderClient, @unchecked Sendable {
    public let provider: ProviderKind = .gemini
    public let defaultCoordFormat: CoordFormat = .yx1000
    public let defaultEndpointBase: String
    private let session: URLSession

    public init(
        session: URLSession = HTTPTransport.makeDefaultSession(),
        defaultEndpointBase: String = "https://generativelanguage.googleapis.com/v1beta/models"
    ) {
        self.session = session
        self.defaultEndpointBase = defaultEndpointBase
    }

    public func buildURLRequest(for request: BrainProviderRequest, apiKey: String) throws -> URLRequest {
        let model = request.modelId.isEmpty ? ProviderDefaults.geminiDefault : request.modelId
        guard model.range(of: #"^[a-zA-Z0-9._-]+$"#, options: .regularExpression) != nil else {
            throw AppError(code: .invalidInput, userMessage: "Invalid Gemini model ID.")
        }
        let rawURL: String
        if let override = request.endpointOverride, !override.isEmpty {
            let trimmed = override.hasSuffix("/") ? String(override.dropLast()) : override
            rawURL = trimmed.contains(":streamGenerateContent")
                ? trimmed
                : "\(trimmed)/\(model):streamGenerateContent?alt=sse"
        } else {
            rawURL = "\(defaultEndpointBase)/\(model):streamGenerateContent?alt=sse"
        }
        let url = try HTTPTransport.validateEndpointURL(rawURL, allowLoopbackHTTP: true)

        var body: [String: Any] = [:]
        if !request.systemPrompt.isEmpty {
            body["systemInstruction"] = ["parts": [["text": request.systemPrompt]]]
        }
        body["contents"] = request.messages.map { message -> [String: Any] in
            var parts: [[String: Any]] = [["text": message.text]]
            if let data = message.imageData {
                parts.append([
                    "inlineData": [
                        "mimeType": message.imageMimeType ?? "image/jpeg",
                        "data": data.base64EncodedString()
                    ]
                ])
            }
            let role = message.role == .assistant ? "model" : "user"
            return ["role": role, "parts": parts]
        }

        var generationConfig: [String: Any] = [
            "maxOutputTokens": request.maxOutputTokens
        ]
        if let temperature = request.temperature {
            generationConfig["temperature"] = temperature
        }
        switch request.thinkingLevel {
        case .none, .minimal:
            generationConfig["thinkingConfig"] = ["thinkingBudget": 0]
        case .low:
            generationConfig["thinkingConfig"] = ["thinkingBudget": 512]
        case .medium:
            generationConfig["thinkingConfig"] = ["thinkingBudget": 2048]
        case .high:
            generationConfig["thinkingConfig"] = ["thinkingBudget": 8192]
        }
        body["generationConfig"] = generationConfig

        var toolsArray: [[String: Any]] = []
        if !request.tools.isEmpty {
            let declarations: [[String: Any]] = request.tools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": tool.inputSchema.toAny()
                ]
            }
            toolsArray.append(["functionDeclarations": declarations])
        }
        if request.enableWebSearch {
            toolsArray.append(["google_search": [String: Any]()])
        }
        if !toolsArray.isEmpty {
            body["tools"] = toolsArray
        }

        var urlRequest = URLRequest(url: url, timeoutInterval: request.timeoutSeconds)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        for (k, v) in request.extraHeaders {
            urlRequest.setValue(v, forHTTPHeaderField: k)
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    public func stream(
        _ request: BrainProviderRequest,
        apiKey: String?
    ) -> AsyncThrowingStream<BrainStreamChunk, Error> {
        HTTPTransport.makeStream { [self] continuation in
            guard let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AppError(
                    code: .noProviderConfigured,
                    userMessage: "Gemini API key is missing.",
                    suggestedAction: "Add your Gemini API key in Settings → Models & Keys."
                )
            }
            let model = request.modelId.isEmpty ? ProviderDefaults.geminiDefault : request.modelId
            let urlRequest = try buildURLRequest(for: request, apiKey: apiKey)
            let state = UsageState()
            let started = ContinuousClock.now
            let ttftBox = TTFTBox()

            let pending = PendingProviderTools()
            do {
                try await HTTPTransport.streamSSE(
                    request: urlRequest,
                    session: session,
                    providerLabel: "Gemini"
                ) { event in
                    let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty || trimmed == "[DONE]" { return }
                    let json = try HTTPTransport.eventObject(trimmed, event: event.event, provider: "Gemini")
                    let chunks = Self.parsePayload(json: json, modelId: model, started: started, ttftBox: ttftBox, usageState: state)
                    for chunk in chunks where try !pending.hold(chunk) { continuation.yield(chunk) }
                }
                for chunk in try pending.finish(state.finishReason, allowed: ["STOP"]) { continuation.yield(chunk) }
                if let usage = state.buildUsage(provider: .gemini, modelId: model, started: started, ttftMs: ttftBox.value) {
                    continuation.yield(.usage(usage))
                }
                continuation.yield(.done(finishReason: state.finishReason))
            } catch {
                throw HTTPTransport.mapTransportError(error, providerLabel: "Gemini")
            }
        }
    }

    private static func parsePayload(
        json: [String: Any],
        modelId: String,
        started: ContinuousClock.Instant,
        ttftBox: TTFTBox,
        usageState: UsageState
    ) -> [BrainStreamChunk] {
        var emitted: [BrainStreamChunk] = []

        if let candidates = json["candidates"] as? [[String: Any]], let first = candidates.first {
            if let finish = first["finishReason"] as? String {
                usageState.finishReason = finish
            }
            if let content = first["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                for part in parts {
                    if (part["thought"] as? Bool) == true {
                        continue
                    }
                    if let text = part["text"] as? String, !text.isEmpty {
                        ttftBox.recordIfNeeded(since: started)
                        emitted.append(.textDelta(text))
                    }
                    if let fc = part["functionCall"] as? [String: Any],
                       let name = fc["name"] as? String {
                        ttftBox.recordIfNeeded(since: started)
                        let callId = (fc["id"] as? String) ?? UUID().uuidString.lowercased()
                        let argsAny = fc["args"] ?? [String: Any]()
                        let argsValue = JSONValue.from(jsonObject: argsAny)
                        let argsJSON: String
                        if let raw = try? JSONSerialization.data(withJSONObject: argsAny),
                           let str = String(data: raw, encoding: .utf8) {
                            argsJSON = str
                        } else {
                            argsJSON = "{}"
                        }
                        emitted.append(.toolCall(ToolCallDraft(
                            callId: callId,
                            name: name,
                            argumentsJSON: argsJSON,
                            parsedArguments: argsValue
                        )))
                    }
                }
            }
            if let grounding = first["groundingMetadata"] as? [String: Any],
               let chunks = grounding["groundingChunks"] as? [[String: Any]] {
                for chunk in chunks {
                    guard let web = chunk["web"] as? [String: Any],
                          let uri = web["uri"] as? String,
                          uri.hasPrefix("https://") || uri.hasPrefix("http://") else {
                        continue
                    }
                    let title = (web["title"] as? String) ?? uri
                    emitted.append(.citation(Citation(title: title, url: uri, source: "google_search")))
                }
            }
        }

        if let usage = json["usageMetadata"] as? [String: Any] {
            if let input = usage["promptTokenCount"] as? Int {
                usageState.inputTokens = input
            }
            if let output = usage["candidatesTokenCount"] as? Int {
                usageState.outputTokens = output
            }
        }

        return emitted
    }
}

// MARK: - Small Thread-Safe Accumulators for SSE Closures

final class TTFTBox: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: Int?

    var value: Int? {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func recordIfNeeded(since start: ContinuousClock.Instant) {
        lock.lock()
        defer { lock.unlock() }
        guard recorded == nil else { return }
        let elapsed = start.duration(to: .now)
        recorded = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}

final class UsageState: @unchecked Sendable {
    private let lock = NSLock()
    private var _inputTokens: Int = 0
    private var _outputTokens: Int = 0
    private var _finishReason: String?

    var inputTokens: Int {
        get { lock.lock(); defer { lock.unlock() }; return _inputTokens }
        set { lock.lock(); defer { lock.unlock() }; _inputTokens = newValue }
    }

    var outputTokens: Int {
        get { lock.lock(); defer { lock.unlock() }; return _outputTokens }
        set { lock.lock(); defer { lock.unlock() }; _outputTokens = newValue }
    }

    var finishReason: String? {
        get { lock.lock(); defer { lock.unlock() }; return _finishReason }
        set { lock.lock(); defer { lock.unlock() }; _finishReason = newValue }
    }

    func buildUsage(provider: ProviderKind, modelId: String, started: ContinuousClock.Instant, ttftMs: Int?) -> UsagePayload? {
        lock.lock()
        let inTok = _inputTokens
        let outTok = _outputTokens
        lock.unlock()
        guard inTok > 0 || outTok > 0 || ttftMs != nil else { return nil }
        let elapsed = started.duration(to: .now)
        let totalMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        let cost = ProviderDefaults.pricing(for: modelId)?.estimateUSD(inputTokens: inTok, outputTokens: outTok)
        return UsagePayload(
            provider: provider,
            modelId: modelId,
            inputTokens: inTok,
            outputTokens: outTok,
            estimatedCostUSD: cost,
            ttftMs: ttftMs,
            totalMs: totalMs
        )
    }
}
