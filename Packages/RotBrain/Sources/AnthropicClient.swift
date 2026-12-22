import RotCore
import Foundation

/// Direct Anthropic Messages API SSE adapter (`/v1/messages`, `stream: true`).
/// - Prompt caching (`cache_control: ephemeral`) on static system prompt & final tool definition.
/// - Strict tool schema support + `web_search_20250305` grounding hook.
/// - Full incremental `input_json_delta` tool-call accumulation.
public final class AnthropicClient: BrainProviderClient, @unchecked Sendable {
    public let provider: ProviderKind = .anthropic
    public let defaultCoordFormat: CoordFormat = .xyPx
    public let defaultEndpoint: String
    public let anthropicVersion: String
    public let webSearchToolType: String
    private let session: URLSession

    public init(
        session: URLSession = HTTPTransport.makeDefaultSession(),
        defaultEndpoint: String = "https://api.anthropic.com/v1/messages",
        anthropicVersion: String = "2023-06-01",
        webSearchToolType: String = "web_search_20250305"
    ) {
        self.session = session
        self.defaultEndpoint = defaultEndpoint
        self.anthropicVersion = anthropicVersion
        self.webSearchToolType = webSearchToolType
    }

    public func buildURLRequest(for request: BrainProviderRequest, apiKey: String) throws -> URLRequest {
        let model = request.modelId.isEmpty ? ProviderDefaults.anthropicFast : request.modelId
        let rawURL = (request.endpointOverride?.isEmpty == false) ? request.endpointOverride! : defaultEndpoint
        let url = try HTTPTransport.validateEndpointURL(rawURL, allowLoopbackHTTP: true)

        var body: [String: Any] = [
            "model": model,
            "max_tokens": request.maxOutputTokens,
            "stream": true
        ]
        if let temperature = request.temperature {
            body["temperature"] = temperature
        }
        if !request.systemPrompt.isEmpty {
            body["system"] = [[
                "type": "text",
                "text": request.systemPrompt,
                "cache_control": ["type": "ephemeral"]
            ]]
        }

        body["messages"] = request.messages.map { message -> [String: Any] in
            var content: [[String: Any]] = []
            if let data = message.imageData {
                content.append([
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": message.imageMimeType ?? "image/jpeg",
                        "data": data.base64EncodedString()
                    ]
                ])
            }
            content.append(["type": "text", "text": message.text])
            return [
                "role": message.role == .assistant ? "assistant" : "user",
                "content": content
            ]
        }

        var tools: [[String: Any]] = request.tools.enumerated().map { idx, tool in
            var dict: [String: Any] = [
                "name": tool.name,
                "description": tool.description,
                "input_schema": tool.inputSchema.toAny()
            ]
            if idx == request.tools.count - 1 && !request.enableWebSearch {
                dict["cache_control"] = ["type": "ephemeral"]
            }
            return dict
        }
        if request.enableWebSearch {
            tools.append([
                "type": webSearchToolType,
                "name": "web_search",
                "max_uses": 5
            ])
        }
        if !tools.isEmpty {
            body["tools"] = tools
        }

        switch request.thinkingLevel {
        case .medium:
            body["thinking"] = ["type": "enabled", "budget_tokens": 2048]
        case .high:
            body["thinking"] = ["type": "enabled", "budget_tokens": 4096]
        case .none, .minimal, .low:
            break
        }

        var urlRequest = URLRequest(url: url, timeoutInterval: request.timeoutSeconds)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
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
                    userMessage: "Anthropic API key is missing.",
                    suggestedAction: "Add your Anthropic API key in Settings → Models & Keys."
                )
            }
            let model = request.modelId.isEmpty ? ProviderDefaults.anthropicFast : request.modelId
            let urlRequest = try buildURLRequest(for: request, apiKey: apiKey)
            let decoder = AnthropicStreamState()
            let usageState = UsageState()
            let ttftBox = TTFTBox()
            let started = ContinuousClock.now

            let pending = PendingProviderTools()
            do {
                try await HTTPTransport.streamSSE(
                    request: urlRequest,
                    session: session,
                    providerLabel: "Anthropic"
                ) { event in
                    let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
                    let json = try HTTPTransport.eventObject(trimmed, event: event.event, provider: "Anthropic")
                    let eventType = event.event ?? (json["type"] as? String) ?? ""
                    let chunks = decoder.handle(eventType: eventType, json: json, started: started, ttftBox: ttftBox, usageState: usageState)
                    for chunk in chunks where try !pending.hold(chunk) { continuation.yield(chunk) }
                }
                guard !decoder.hasIncompleteCalls else { throw BrainService.invalidReply }
                for chunk in try pending.finish(usageState.finishReason, allowed: ["end_turn", "tool_use", "stop_sequence"]) {
                    continuation.yield(chunk)
                }
                if let usage = usageState.buildUsage(provider: .anthropic, modelId: model, started: started, ttftMs: ttftBox.value) {
                    continuation.yield(.usage(usage))
                }
                continuation.yield(.done(finishReason: usageState.finishReason))
            } catch {
                throw HTTPTransport.mapTransportError(error, providerLabel: "Anthropic")
            }
        }
    }
}

private final class AnthropicStreamState: @unchecked Sendable {
    private struct ActiveTool {
        let id: String
        let name: String
        var jsonBuffer: String
    }

    private let lock = NSLock()
    var hasIncompleteCalls: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !activeTools.isEmpty
    }
    private var activeTools: [Int: ActiveTool] = [:]

    func handle(
        eventType: String,
        json: [String: Any],
        started: ContinuousClock.Instant,
        ttftBox: TTFTBox,
        usageState: UsageState
    ) -> [BrainStreamChunk] {
        lock.lock()
        defer { lock.unlock() }

        var output: [BrainStreamChunk] = []
        switch eventType {
        case "message_start":
            if let message = json["message"] as? [String: Any],
               let usage = message["usage"] as? [String: Any],
               let input = usage["input_tokens"] as? Int {
                usageState.inputTokens = input
            }

        case "content_block_start":
            let index = (json["index"] as? Int) ?? 0
            if let block = json["content_block"] as? [String: Any],
               let kind = block["type"] as? String {
                if kind == "tool_use" {
                    let id = (block["id"] as? String) ?? UUID().uuidString.lowercased()
                    let name = (block["name"] as? String) ?? ""
                    var initial = ""
                    if let input = block["input"] as? [String: Any], !input.isEmpty,
                       let data = try? JSONSerialization.data(withJSONObject: input),
                       let text = String(data: data, encoding: .utf8) {
                        initial = text
                    }
                    activeTools[index] = ActiveTool(id: id, name: name, jsonBuffer: initial)
                } else if kind == "text", let text = block["text"] as? String, !text.isEmpty {
                    ttftBox.recordIfNeeded(since: started)
                    output.append(.textDelta(text))
                }
            }

        case "content_block_delta":
            let index = (json["index"] as? Int) ?? 0
            if let delta = json["delta"] as? [String: Any],
               let deltaType = delta["type"] as? String {
                switch deltaType {
                case "text_delta":
                    if let text = delta["text"] as? String, !text.isEmpty {
                        ttftBox.recordIfNeeded(since: started)
                        output.append(.textDelta(text))
                    }
                case "input_json_delta":
                    if let partial = delta["partial_json"] as? String, var tool = activeTools[index] {
                        tool.jsonBuffer += partial
                        activeTools[index] = tool
                    }
                case "citations_delta":
                    if let citation = delta["citation"] as? [String: Any],
                       let url = citation["url"] as? String,
                       url.hasPrefix("https://") || url.hasPrefix("http://") {
                        let title = (citation["title"] as? String) ?? url
                        let snippet = citation["cited_text"] as? String
                        output.append(.citation(Citation(title: title, url: url, snippet: snippet, source: "anthropic_search")))
                    }
                default:
                    break
                }
            }

        case "content_block_stop":
            let index = (json["index"] as? Int) ?? 0
            if let tool = activeTools.removeValue(forKey: index) {
                ttftBox.recordIfNeeded(since: started)
                output.append(.toolCall(ToolCallDraft.make(callId: tool.id, name: tool.name, argumentsJSON: tool.jsonBuffer)))
            }

        case "message_delta":
            if let delta = json["delta"] as? [String: Any],
               let stopReason = delta["stop_reason"] as? String {
                usageState.finishReason = stopReason
            }
            if let usage = json["usage"] as? [String: Any],
               let outTokens = usage["output_tokens"] as? Int {
                usageState.outputTokens = outTokens
            }

        default:
            break
        }
        return output
    }
}
