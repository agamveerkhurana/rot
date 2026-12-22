import RotCore
import Foundation

public enum OpenAIWireFormat: String, Sendable {
    case responsesAPI
    case chatCompletions
}

/// Unified streaming SSE client for OpenAI (Responses API & Chat Completions),
/// OpenRouter, Groq, Cerebras, and any user-configured OpenAI-compatible server.
public final class OpenAICompatClient: BrainProviderClient, @unchecked Sendable {
    public let provider: ProviderKind
    public let defaultCoordFormat: CoordFormat
    public let wireFormat: OpenAIWireFormat
    public let defaultEndpoint: String
    public let defaultModelId: String
    private let providerLabel: String
    private let session: URLSession

    public init(
        provider: ProviderKind,
        wireFormat: OpenAIWireFormat,
        defaultEndpoint: String,
        defaultModelId: String,
        defaultCoordFormat: CoordFormat = .xy01,
        providerLabel: String? = nil,
        session: URLSession = HTTPTransport.makeDefaultSession()
    ) {
        self.provider = provider
        self.wireFormat = wireFormat
        self.defaultEndpoint = defaultEndpoint
        self.defaultModelId = defaultModelId
        self.defaultCoordFormat = defaultCoordFormat
        self.providerLabel = providerLabel ?? provider.rawValue
        self.session = session
    }

    public static func openAI(session: URLSession = HTTPTransport.makeDefaultSession()) -> OpenAICompatClient {
        OpenAICompatClient(
            provider: .openAI,
            wireFormat: .responsesAPI,
            defaultEndpoint: "https://api.openai.com/v1/responses",
            defaultModelId: ProviderDefaults.openAIVision,
            defaultCoordFormat: .xyPx,
            providerLabel: "OpenAI",
            session: session
        )
    }

    public static func openRouter(session: URLSession = HTTPTransport.makeDefaultSession()) -> OpenAICompatClient {
        OpenAICompatClient(
            provider: .openRouter,
            wireFormat: .chatCompletions,
            defaultEndpoint: "https://openrouter.ai/api/v1/chat/completions",
            defaultModelId: ProviderDefaults.openRouterFast,
            defaultCoordFormat: .yx1000,
            providerLabel: "OpenRouter",
            session: session
        )
    }

    public static func groq(session: URLSession = HTTPTransport.makeDefaultSession()) -> OpenAICompatClient {
        OpenAICompatClient(
            provider: .groq,
            wireFormat: .chatCompletions,
            defaultEndpoint: "https://api.groq.com/openai/v1/chat/completions",
            defaultModelId: ProviderDefaults.groqFast,
            defaultCoordFormat: .xy1000,
            providerLabel: "Groq",
            session: session
        )
    }

    public static func cerebras(session: URLSession = HTTPTransport.makeDefaultSession()) -> OpenAICompatClient {
        OpenAICompatClient(
            provider: .cerebras,
            wireFormat: .chatCompletions,
            defaultEndpoint: "https://api.cerebras.ai/v1/chat/completions",
            defaultModelId: ProviderDefaults.cerebrasFast,
            defaultCoordFormat: .xy1000,
            providerLabel: "Cerebras",
            session: session
        )
    }

    public func buildURLRequest(for request: BrainProviderRequest, apiKey: String) throws -> URLRequest {
        let model = request.modelId.isEmpty ? defaultModelId : request.modelId
        let rawURL = (request.endpointOverride?.isEmpty == false) ? request.endpointOverride! : defaultEndpoint
        let url = try HTTPTransport.validateEndpointURL(rawURL, allowLoopbackHTTP: true)

        let body: [String: Any]
        switch wireFormat {
        case .responsesAPI:
            body = buildResponsesBody(request: request, model: model)
        case .chatCompletions:
            body = buildChatCompletionsBody(request: request, model: model)
        }

        var urlRequest = URLRequest(url: url, timeoutInterval: request.timeoutSeconds)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if provider == .openRouter {
            urlRequest.setValue("Rot", forHTTPHeaderField: "X-Title")
        }
        for (k, v) in request.extraHeaders {
            urlRequest.setValue(v, forHTTPHeaderField: k)
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    private func buildResponsesBody(request: BrainProviderRequest, model: String) -> [String: Any] {
        var input: [[String: Any]] = []
        if !request.systemPrompt.isEmpty {
            input.append([
                "role": "developer",
                "content": [["type": "input_text", "text": request.systemPrompt]]
            ])
        }
        for message in request.messages {
            var parts: [[String: Any]] = []
            let textType = message.role == .assistant ? "output_text" : "input_text"
            parts.append(["type": textType, "text": message.text])
            if let data = message.imageData, message.role == .user {
                let mime = message.imageMimeType ?? "image/jpeg"
                parts.append([
                    "type": "input_image",
                    "image_url": "data:\(mime);base64,\(data.base64EncodedString())"
                ])
            }
            input.append(["role": message.role.rawValue, "content": parts])
        }

        var body: [String: Any] = [
            "model": model,
            "input": input,
            "stream": true,
            "store": !request.storeDisabled,
            "max_output_tokens": request.maxOutputTokens
        ]
        if let temperature = request.temperature {
            body["temperature"] = temperature
        }
        if request.thinkingLevel != .none {
            let effort: String = switch request.thinkingLevel {
            case .none, .minimal: "low"
            case .low: "low"
            case .medium: "medium"
            case .high: "high"
            }
            body["reasoning"] = ["effort": effort]
        }

        var tools: [[String: Any]] = request.tools.map { tool in
            [
                "type": "function",
                "name": tool.name,
                "description": tool.description,
                "parameters": tool.inputSchema.toAny()
            ]
        }
        if request.enableWebSearch {
            tools.append(["type": "web_search"])
        }
        if !tools.isEmpty {
            body["tools"] = tools
        }
        return body
    }

    private func buildChatCompletionsBody(request: BrainProviderRequest, model: String) -> [String: Any] {
        var messages: [[String: Any]] = []
        if !request.systemPrompt.isEmpty {
            messages.append(["role": "system", "content": request.systemPrompt])
        }
        for message in request.messages {
            if let data = message.imageData, message.role == .user {
                let mime = message.imageMimeType ?? "image/jpeg"
                messages.append([
                    "role": "user",
                    "content": [
                        ["type": "text", "text": message.text],
                        ["type": "image_url", "image_url": ["url": "data:\(mime);base64,\(data.base64EncodedString())"]]
                    ]
                ])
            } else {
                messages.append(["role": message.role.rawValue, "content": message.text])
            }
        }

        var body: [String: Any] = [
            "model": model,
            "messages": messages,
            "stream": true,
            "max_tokens": request.maxOutputTokens
        ]
        if provider != .cerebras {
            body["stream_options"] = ["include_usage": true]
        }
        if let temperature = request.temperature {
            body["temperature"] = temperature
        }
        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { tool -> [String: Any] in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": tool.inputSchema.toAny()
                    ]
                ]
            }
            body["tool_choice"] = "auto"
        }
        return body
    }

    public func stream(
        _ request: BrainProviderRequest,
        apiKey: String?
    ) -> AsyncThrowingStream<BrainStreamChunk, Error> {
        HTTPTransport.makeStream { [self] continuation in
            guard let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AppError(
                    code: .noProviderConfigured,
                    userMessage: "\(providerLabel) API key is missing.",
                    suggestedAction: "Add your \(providerLabel) API key in Settings → Models & Keys."
                )
            }
            let model = request.modelId.isEmpty ? defaultModelId : request.modelId
            let urlRequest = try buildURLRequest(for: request, apiKey: apiKey)
            let usageState = UsageState()
            let ttftBox = TTFTBox()
            let started = ContinuousClock.now
            let chatState = ChatCompletionsStreamState()
            let responsesState = ResponsesStreamState()

            let pending = PendingProviderTools()
            do {
                try await HTTPTransport.streamSSE(
                    request: urlRequest,
                    session: session,
                    providerLabel: providerLabel
                ) { event in
                    let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { return }
                    if trimmed == "[DONE]" { return }
                    let json = try HTTPTransport.eventObject(trimmed, event: event.event, provider: providerLabel)
                    let chunks: [BrainStreamChunk]
                    switch wireFormat {
                    case .responsesAPI:
                        let eventType = event.event ?? (json["type"] as? String) ?? ""
                        chunks = try responsesState.handle(
                            eventType: eventType,
                            json: json,
                            providerLabel: providerLabel,
                            started: started,
                            ttftBox: ttftBox,
                            usageState: usageState
                        )
                    case .chatCompletions:
                        chunks = chatState.handle(
                            json: json,
                            started: started,
                            ttftBox: ttftBox,
                            usageState: usageState
                        )
                    }
                    for chunk in chunks where try !pending.hold(chunk) { continuation.yield(chunk) }
                }
                guard !responsesState.hasIncompleteCalls else { throw BrainService.invalidReply }
                for chunk in chatState.flushTools() { _ = try pending.hold(chunk) }
                let allowed: Set<String> = wireFormat == .responsesAPI ? ["completed"] : ["stop", "tool_calls"]
                for chunk in try pending.finish(usageState.finishReason, allowed: allowed) { continuation.yield(chunk) }
                if let usage = usageState.buildUsage(provider: provider, modelId: model, started: started, ttftMs: ttftBox.value) {
                    continuation.yield(.usage(usage))
                }
                continuation.yield(.done(finishReason: usageState.finishReason))
            } catch {
                throw HTTPTransport.mapTransportError(error, providerLabel: providerLabel)
            }
        }
    }
}

// MARK: - Streaming Accumulators

private final class ChatCompletionsStreamState: @unchecked Sendable {
    private struct PendingTool {
        var id: String
        var name: String
        var args: String
    }

    private let lock = NSLock()
    private var tools: [Int: PendingTool] = [:]

    func handle(
        json: [String: Any],
        started: ContinuousClock.Instant,
        ttftBox: TTFTBox,
        usageState: UsageState
    ) -> [BrainStreamChunk] {
        lock.lock()
        defer { lock.unlock() }
        var output: [BrainStreamChunk] = []

        if let choices = json["choices"] as? [[String: Any]], let first = choices.first {
            if let finish = first["finish_reason"] as? String {
                usageState.finishReason = finish
            }
            if let delta = first["delta"] as? [String: Any] {
                if let content = delta["content"] as? String, !content.isEmpty {
                    ttftBox.recordIfNeeded(since: started)
                    output.append(.textDelta(content))
                }
                if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                    for tc in toolCalls {
                        let idx = (tc["index"] as? Int) ?? 0
                        var entry = tools[idx] ?? PendingTool(id: UUID().uuidString.lowercased(), name: "", args: "")
                        if let id = tc["id"] as? String, !id.isEmpty {
                            entry.id = id
                        }
                        if let fn = tc["function"] as? [String: Any] {
                            if let name = fn["name"] as? String, !name.isEmpty {
                                entry.name += name
                            }
                            if let args = fn["arguments"] as? String {
                                entry.args += args
                            }
                        }
                        tools[idx] = entry
                    }
                }
            }
        }

        if let usage = json["usage"] as? [String: Any] {
            if let input = usage["prompt_tokens"] as? Int {
                usageState.inputTokens = input
            }
            if let out = usage["completion_tokens"] as? Int {
                usageState.outputTokens = out
            }
        }
        return output
    }

    func flushTools() -> [BrainStreamChunk] {
        lock.lock()
        defer { lock.unlock() }
        guard !tools.isEmpty else { return [] }
        let ordered = tools.keys.sorted().compactMap { tools.removeValue(forKey: $0) }
        return ordered.filter { !$0.name.isEmpty }.map {
            .toolCall(ToolCallDraft.make(callId: $0.id, name: $0.name, argumentsJSON: $0.args))
        }
    }
}

private final class ResponsesStreamState: @unchecked Sendable {
    private struct PendingCall {
        var callId: String
        var name: String
        var args: String
    }

    private let lock = NSLock()
    private var callsByItemId: [String: PendingCall] = [:]
    private var emittedIds: Set<String> = []

    func handle(
        eventType: String,
        json: [String: Any],
        providerLabel: String,
        started: ContinuousClock.Instant,
        ttftBox: TTFTBox,
        usageState: UsageState
    ) throws -> [BrainStreamChunk] {
        lock.lock()
        defer { lock.unlock() }
        var output: [BrainStreamChunk] = []

        switch eventType {
        case "response.output_text.delta":
            if let delta = json["delta"] as? String, !delta.isEmpty {
                ttftBox.recordIfNeeded(since: started)
                output.append(.textDelta(delta))
            }

        case "response.output_item.added":
            if let item = json["item"] as? [String: Any],
               (item["type"] as? String) == "function_call" {
                let itemId = (item["id"] as? String) ?? UUID().uuidString.lowercased()
                let callId = (item["call_id"] as? String) ?? itemId
                let name = (item["name"] as? String) ?? ""
                let args = (item["arguments"] as? String) ?? ""
                callsByItemId[itemId] = PendingCall(callId: callId, name: name, args: args)
            }

        case "response.function_call_arguments.delta":
            if let itemId = json["item_id"] as? String,
               let delta = json["delta"] as? String,
               var entry = callsByItemId[itemId] {
                entry.args += delta
                callsByItemId[itemId] = entry
            }

        case "response.output_item.done":
            if let item = json["item"] as? [String: Any],
               (item["type"] as? String) == "function_call" {
                let itemId = (item["id"] as? String) ?? ""
                let stored = callsByItemId.removeValue(forKey: itemId)
                let callId = (item["call_id"] as? String) ?? stored?.callId ?? UUID().uuidString.lowercased()
                let name = (item["name"] as? String) ?? stored?.name ?? ""
                let args = (item["arguments"] as? String) ?? stored?.args ?? "{}"
                if !name.isEmpty && !emittedIds.contains(callId) {
                    emittedIds.insert(callId)
                    ttftBox.recordIfNeeded(since: started)
                    output.append(.toolCall(ToolCallDraft.make(callId: callId, name: name, argumentsJSON: args)))
                }
            }

        case "response.output_text.annotation.added":
            if let ann = json["annotation"] as? [String: Any],
               (ann["type"] as? String) == "url_citation",
               let url = ann["url"] as? String,
               url.hasPrefix("https://") || url.hasPrefix("http://") {
                let title = (ann["title"] as? String) ?? url
                output.append(.citation(Citation(title: title, url: url, source: "openai_web_search")))
            }

        case "response.completed":
            if let response = json["response"] as? [String: Any] {
                usageState.finishReason = response["status"] as? String
                if let usage = response["usage"] as? [String: Any] {
                    if let input = usage["input_tokens"] as? Int {
                        usageState.inputTokens = input
                    }
                    if let out = usage["output_tokens"] as? Int {
                        usageState.outputTokens = out
                    }
                }
            }

        case "error", "response.failed", "response.incomplete":
            throw AppError(
                code: .providerUnavailable,
                userMessage: "\(providerLabel) request failed.",
                technicalDetail: "Upstream failure",
                retryable: false
            )

        default:
            break
        }
        return output
    }

    var hasIncompleteCalls: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !callsByItemId.isEmpty
    }
}
