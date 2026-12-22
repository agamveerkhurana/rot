import RotCore
import Foundation

// MARK: - Thinking & Coordinate Conventions

public enum ThinkingLevel: String, Codable, Sendable {
    case none
    case minimal
    case low
    case medium
    case high
}

public enum CoordFormat: String, Codable, Sendable {
    /// Gemini native spatial format: `[y, x]` integer/float in `0...1000`.
    case yx1000 = "yx_1000"
    /// Qwen3-VL format: `[x, y]` integer/float in `0...1000`.
    case xy1000 = "xy_1000"
    /// Anthropic Computer Use / pixel format: `[x, y]` in sent-image pixels.
    case xyPx = "xy_px"
    /// Canonical normalized top-left format: `[x, y]` in `0...1`.
    case xy01 = "xy_01"
}

// MARK: - Adapter-Side Coordinate Normalization (C5)

public enum CoordinateNormalizer {
    public static func normalizePoint(
        _ pair: [Double],
        format: CoordFormat,
        imageSize: PixelSize? = nil
    ) -> NormalizedPoint? {
        guard pair.count >= 2, pair[0].isFinite, pair[1].isFinite else { return nil }
        switch format {
        case .yx1000:
            let y = pair[0] / 1000.0
            let x = pair[1] / 1000.0
            return NormalizedPoint(x: x, y: y)
        case .xy1000:
            let x = pair[0] / 1000.0
            let y = pair[1] / 1000.0
            return NormalizedPoint(x: x, y: y)
        case .xyPx:
            guard let size = imageSize, size.width > 0, size.height > 0 else { return nil }
            let x = pair[0] / Double(size.width)
            let y = pair[1] / Double(size.height)
            return NormalizedPoint(x: x, y: y)
        case .xy01:
            return NormalizedPoint(x: pair[0], y: pair[1])
        }
    }

    public static func normalizePoint(
        x: Double,
        y: Double,
        format: CoordFormat,
        imageSize: PixelSize? = nil
    ) -> NormalizedPoint? {
        switch format {
        case .yx1000:
            // Named x/y fields are unambiguous; still convert from 0...1000 scale.
            return NormalizedPoint(x: x / 1000.0, y: y / 1000.0)
        case .xy1000:
            return NormalizedPoint(x: x / 1000.0, y: y / 1000.0)
        case .xyPx:
            guard let size = imageSize, size.width > 0, size.height > 0 else { return nil }
            return NormalizedPoint(x: x / Double(size.width), y: y / Double(size.height))
        case .xy01:
            return NormalizedPoint(x: x, y: y)
        }
    }
}

// MARK: - Provider Messages & Streaming Chunks

public enum BrainMessageRole: String, Codable, Sendable {
    case system
    case user
    case assistant
}

public struct BrainMessage: Sendable, Equatable {
    public let role: BrainMessageRole
    public let text: String
    public let imageData: Data?
    public let imageMimeType: String?

    public init(
        role: BrainMessageRole,
        text: String,
        imageData: Data? = nil,
        imageMimeType: String? = nil
    ) {
        self.role = role
        self.text = text
        self.imageData = imageData
        self.imageMimeType = imageMimeType
    }
}

public struct BrainProviderRequest: Sendable, Equatable {
    public let role: ModelRole
    public let turnId: TurnID
    public let modelId: String
    public let systemPrompt: String
    public let messages: [BrainMessage]
    public let tools: [ToolDefinition]
    public let temperature: Double?
    public let maxOutputTokens: Int
    public let thinkingLevel: ThinkingLevel
    public let storeDisabled: Bool
    public let zeroDataRetention: Bool
    public let enableWebSearch: Bool
    public let timeoutSeconds: TimeInterval
    public let endpointOverride: String?
    public let extraHeaders: [String: String]

    public init(
        turnId: TurnID,
        role: ModelRole = .fast,
        modelId: String,
        systemPrompt: String,
        messages: [BrainMessage],
        tools: [ToolDefinition] = [],
        temperature: Double? = nil,
        maxOutputTokens: Int = 2048,
        thinkingLevel: ThinkingLevel = .minimal,
        storeDisabled: Bool = true,
        zeroDataRetention: Bool = true,
        enableWebSearch: Bool = false,
        timeoutSeconds: TimeInterval = 45,
        endpointOverride: String? = nil,
        extraHeaders: [String: String] = [:]
    ) {
        self.turnId = turnId
        self.role = role
        self.modelId = modelId
        self.systemPrompt = systemPrompt
        self.messages = messages
        self.tools = tools
        self.temperature = temperature
        self.maxOutputTokens = maxOutputTokens
        self.thinkingLevel = thinkingLevel
        self.storeDisabled = storeDisabled
        self.zeroDataRetention = zeroDataRetention
        self.enableWebSearch = enableWebSearch
        self.timeoutSeconds = timeoutSeconds
        self.endpointOverride = endpointOverride
        self.extraHeaders = extraHeaders
    }
}

public struct ToolCallDraft: Sendable, Equatable {
    public let callId: String
    public let name: String
    public let argumentsJSON: String
    public let parsedArguments: JSONValue

    public init(callId: String, name: String, argumentsJSON: String, parsedArguments: JSONValue) {
        self.callId = callId
        self.name = name
        self.argumentsJSON = argumentsJSON
        self.parsedArguments = parsedArguments
    }

    public static func make(callId: String, name: String, argumentsJSON: String) -> ToolCallDraft {
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? "{}" : trimmed
        let parsed: JSONValue
        if let data = effective.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) {
            parsed = decoded
        } else {
            parsed = .object([:])
        }
        return ToolCallDraft(callId: callId, name: name, argumentsJSON: effective, parsedArguments: parsed)
    }
}

public enum BrainStreamChunk: Sendable, Equatable {
    case textDelta(String)
    case toolCall(ToolCallDraft)
    /// Raw pieces of a tool call still being written, for showing progress.
    case citation(Citation)
    case usage(UsagePayload)
    case done(finishReason: String?)
}

public protocol BrainProviderClient: Sendable {
    var provider: ProviderKind { get }
    var defaultCoordFormat: CoordFormat { get }
    func stream(
        _ request: BrainProviderRequest,
        apiKey: String?
    ) -> AsyncThrowingStream<BrainStreamChunk, Error>
}

// MARK: - Verified Dec 2026 Model Defaults & Keychain Accounts (C7)

public struct ModelPricing: Sendable, Equatable {
    public let inputUSDPerMillion: Double
    public let outputUSDPerMillion: Double

    public init(inputUSDPerMillion: Double, outputUSDPerMillion: Double) {
        self.inputUSDPerMillion = inputUSDPerMillion
        self.outputUSDPerMillion = outputUSDPerMillion
    }

    public func estimateUSD(inputTokens: Int, outputTokens: Int) -> Double {
        (Double(inputTokens) * inputUSDPerMillion + Double(outputTokens) * outputUSDPerMillion) / 1_000_000.0
    }
}

public enum ProviderDefaults {
    public static let geminiDefault = "gemini-helium"
    public static let geminiBudget = "gemini-3.5-flash-lite"
    public static let anthropicFast = "claude-haiku-5-5"
    public static let anthropicSmart = "claude-sonnet-5-5"
    public static let openAIFast = "gpt-6-luna"
    public static let openAIVision = "gpt-6.1-terra"
    public static let openAISmart = "gpt-6.2-sol"
    public static let openRouterFast = "google/gemini-helium"
    public static let openRouterSmart = "anthropic/claude-sonnet-5-5"
    public static let groqFast = "openai/gpt-oss-20b"
    public static let groqVision = "qwen/qwen3.8-27b"
    public static let cerebrasFast = "gpt-oss-120b"
    public static let localMLXDefault = "mlx-community/Qwen3-VL-8B-Instruct-4bit"
    public static let localMLXRecommended4B = "mlx-community/Qwen3-VL-4B-Instruct-4bit"

    public static func secretAccount(for provider: ProviderKind) -> String? {
        switch provider {
        case .gemini: "api.gemini"
        case .anthropic: "api.anthropic"
        case .openAI: "api.openai"
        case .openRouter: "api.openrouter"
        case .groq: "api.groq"
        case .cerebras: "api.cerebras"
        case .codexCLI, .claudeCLI, .localMLX: nil
        }
    }

    /// Only configured adapter/model pairs with an image input contract may receive frames.
    public static func acceptsImage(_ model: String, for provider: ProviderKind) -> Bool {
        switch provider {
        case .gemini: [geminiDefault, geminiBudget].contains(model)
        case .anthropic, .claudeCLI: [anthropicFast, anthropicSmart, "claude-opus-5-5"].contains(model)
        case .openAI, .codexCLI: [openAIFast, openAIVision, openAISmart, "gpt-6.3-astra"].contains(model)
        case .openRouter: [openRouterFast, openRouterSmart].contains(model)
        case .groq: model == groqVision
        case .localMLX: [localMLXDefault, localMLXRecommended4B].contains(model)
        case .cerebras: false
        }
    }

    public static func defaultModel(for provider: ProviderKind, role: ModelRole) -> String {
        switch provider {
        case .gemini:
            switch role {
            case .fast: geminiDefault
            case .visionPoint: geminiDefault
            case .drive, .research: geminiDefault
            case .localFallback: geminiBudget
            }
        case .anthropic:
            switch role {
            case .fast: anthropicFast
            case .visionPoint, .drive, .research: anthropicSmart
            case .localFallback: anthropicFast
            }
        case .openAI:
            switch role {
            case .fast: openAIFast
            case .visionPoint, .drive: openAIVision
            case .research: openAISmart
            case .localFallback: openAIFast
            }
        case .openRouter:
            switch role {
            case .fast, .visionPoint: openRouterFast
            case .drive, .research: openRouterSmart
            case .localFallback: openRouterFast
            }
        case .groq:
            switch role {
            case .visionPoint: groqVision
            default: groqFast
            }
        case .cerebras:
            cerebrasFast
        case .claudeCLI:
            switch role {
            case .fast, .localFallback: anthropicFast
            case .visionPoint, .drive, .research: anthropicSmart
            }
        case .codexCLI:
            // Through the CLI the smaller model answers no faster, and it often skips tools or leaves out coordinates.
            openAIVision
        case .localMLX:
            localMLXDefault
        }
    }

    public static func pricing(for modelId: String) -> ModelPricing? {
        switch modelId {
        case "gemini-helium", "gemini-4-hydrogen":
            ModelPricing(inputUSDPerMillion: 1.50, outputUSDPerMillion: 7.50)
        case "gemini-3.5-flash-lite":
            ModelPricing(inputUSDPerMillion: 0.30, outputUSDPerMillion: 2.50)
        case "gemini-3.1-pro-preview":
            ModelPricing(inputUSDPerMillion: 2.00, outputUSDPerMillion: 12.00)
        case "claude-haiku-5-5":
            ModelPricing(inputUSDPerMillion: 0.10, outputUSDPerMillion: 0.50)
        case "claude-sonnet-5-5", "anthropic/claude-sonnet-5-5":
            ModelPricing(inputUSDPerMillion: 2.00, outputUSDPerMillion: 10.00)
        case "claude-opus-5-5":
            ModelPricing(inputUSDPerMillion: 4.00, outputUSDPerMillion: 20.00)
        case "gpt-6-luna":
            ModelPricing(inputUSDPerMillion: 0.10, outputUSDPerMillion: 0.50)
        case "gpt-6.1-terra":
            ModelPricing(inputUSDPerMillion: 1.00, outputUSDPerMillion: 5.00)
        case "gpt-6.2-sol":
            ModelPricing(inputUSDPerMillion: 2.00, outputUSDPerMillion: 10.00)
        case "gpt-6.3-astra":
            ModelPricing(inputUSDPerMillion: 8.00, outputUSDPerMillion: 40.00)
        case "google/gemini-helium":
            ModelPricing(inputUSDPerMillion: 1.50, outputUSDPerMillion: 7.50)
        case "openai/gpt-oss-20b":
            ModelPricing(inputUSDPerMillion: 0.075, outputUSDPerMillion: 0.30)
        case "openai/gpt-oss-120b":
            ModelPricing(inputUSDPerMillion: 0.15, outputUSDPerMillion: 0.60)
        case "qwen/qwen3.8-27b":
            ModelPricing(inputUSDPerMillion: 0.80, outputUSDPerMillion: 4.00)
        case "gpt-oss-120b":
            ModelPricing(inputUSDPerMillion: 0.30, outputUSDPerMillion: 0.72)
        default:
            nil
        }
    }

    public static func defaultConfigurations() -> [ProviderConfig] {
        [
            ProviderConfig(id: "gemini-fast", provider: .gemini, modelId: geminiDefault, priority: 10),
            ProviderConfig(id: "anthropic-fast", provider: .anthropic, modelId: anthropicFast, priority: 20),
            ProviderConfig(id: "openai-fast", provider: .openAI, modelId: openAIVision, priority: 30),
            ProviderConfig(id: "openrouter-default", provider: .openRouter, modelId: openRouterFast, priority: 40),
            ProviderConfig(id: "groq-fast", provider: .groq, modelId: groqFast, priority: 50),
            ProviderConfig(id: "cerebras-fast", provider: .cerebras, modelId: cerebrasFast, priority: 60),
            ProviderConfig(id: "claude-cli", provider: .claudeCLI, modelId: "", enabled: false, priority: 1),
            ProviderConfig(id: "codex-cli", provider: .codexCLI, modelId: "", enabled: false, priority: 2),
            ProviderConfig(id: "local-mlx", provider: .localMLX, modelId: localMLXDefault, priority: 100)
        ]
    }
}

// MARK: - Incremental SSE Parser

public struct SSEEvent: Equatable, Sendable {
    public let event: String?
    public let data: String

    public init(event: String?, data: String) {
        self.event = event
        self.data = data
    }
}

public struct SSEParser: Sendable {
    private var currentEvent: String?
    private var dataLines: [String] = []

    public init() {}

    /// Feeds one line (without trailing `\r`/`\n`). Returns an event on blank-line dispatch.
    public mutating func feed(line rawLine: String) -> SSEEvent? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty {
            return flush()
        }
        if line.hasPrefix(":") {
            // Comment / heartbeat frame.
            return nil
        }
        if let colonIndex = line.firstIndex(of: ":") {
            let field = String(line[..<colonIndex])
            var value = String(line[line.index(after: colonIndex)...])
            if value.hasPrefix(" ") {
                value.removeFirst()
            }
            switch field {
            case "event":
                currentEvent = value
            case "data":
                dataLines.append(value)
            default:
                break
            }
        } else {
            switch line {
            case "event":
                currentEvent = ""
            case "data":
                dataLines.append("")
            default:
                break
            }
        }
        return nil
    }

    public mutating func flush() -> SSEEvent? {
        guard !dataLines.isEmpty else {
            currentEvent = nil
            return nil
        }
        let event = SSEEvent(event: currentEvent, data: dataLines.joined(separator: "\n"))
        currentEvent = nil
        dataLines.removeAll(keepingCapacity: true)
        return event
    }
}

// MARK: - JSONValue Convenience Helpers

extension JSONValue {
    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let v): v
        case .int(let v): Double(v)
        default: nil
        }
    }

    public var intValue: Int? {
        switch self {
        case .int(let v): Int(v)
        case .double(let v): Int(v)
        default: nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public func toAny() -> Any {
        switch self {
        case .null: NSNull()
        case .bool(let v): v
        case .int(let v): v
        case .double(let v): v
        case .string(let v): v
        case .array(let v): v.map { $0.toAny() }
        case .object(let v): v.mapValues { $0.toAny() }
        }
    }

    public static func from(jsonObject: Any) -> JSONValue {
        if jsonObject is NSNull {
            return .null
        }
        if let num = jsonObject as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let double = num.doubleValue
            if floor(double) == double, double >= Double(Int64.min), double <= Double(Int64.max),
               String(cString: num.objCType) != "d", String(cString: num.objCType) != "f" {
                return .int(num.int64Value)
            }
            return .double(double)
        }
        if let str = jsonObject as? String {
            return .string(str)
        }
        if let arr = jsonObject as? [Any] {
            return .array(arr.map(from(jsonObject:)))
        }
        if let dict = jsonObject as? [String: Any] {
            return .object(dict.mapValues(from(jsonObject:)))
        }
        return .null
    }
}

extension ToolCallDraft {
    func validate(against tools: [ToolDefinition]) throws {
        guard let schema = tools.first(where: { $0.name == name })?.inputSchema,
              argumentsJSON.utf8.count <= 2_097_152,
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: Data(argumentsJSON.utf8)),
              decoded == parsedArguments, Self.matches(decoded, schema) else { throw BrainService.invalidReply }
    }

    private static func matches(_ value: JSONValue, _ schema: JSONValue) -> Bool {
        guard let rules = schema.objectValue else { return false }
        if let choices = rules["enum"]?.arrayValue, !choices.contains(value) { return false }
        switch rules["type"]?.stringValue {
        case "object":
            guard let object = value.objectValue else { return false }
            let required = rules["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            guard required.allSatisfy({ object[$0] != nil }) else { return false }
            for (key, child) in rules["properties"]?.objectValue ?? [:] {
                if let entry = object[key], !matches(entry, child) { return false }
            }
            return true
        case "array":
            guard let values = value.arrayValue, values.count >= (rules["minItems"]?.intValue ?? 0),
                  values.count <= (rules["maxItems"]?.intValue ?? 4096) else { return false }
            guard let item = rules["items"] else { return true }
            return values.allSatisfy { matches($0, item) }
        case "string": return value.stringValue != nil
        case "boolean": return value.boolValue != nil
        case "number": return value.doubleValue?.isFinite == true
        case "integer": return value.doubleValue.flatMap(Int.init(exactly:)) != nil
        default: return true
        }
    }
}

extension BrainProviderRequest {
    /// Describe the setting encoded by the adapter. A missing price or token
    /// count is unknown, including for subscription-based CLI requests.
    func report(_ usage: UsagePayload) -> UsagePayload {
        let level = thinkingLevel
        let reasoning: String?
        switch usage.provider {
        case .gemini:
            let tokens = switch level {
            case .none, .minimal: 0
            case .low: 512
            case .medium: 2048
            case .high: 8192
            }
            reasoning = "\(tokens) thinking tokens requested"
        case .anthropic:
            switch level {
            case .medium: reasoning = "2048 thinking tokens requested"
            case .high: reasoning = "4096 thinking tokens requested"
            default: reasoning = "Default reasoning"
            }
        case .openAI:
            reasoning = level == .none ? nil : "\(level == .minimal ? "Low" : level.rawValue.capitalized) effort"
        case .claudeCLI:
            reasoning = level == .high ? "High effort" : level == .medium || modelId.contains("haiku") ? "Medium effort" : "Low effort"
        case .codexCLI: reasoning = "Low effort"
        default: reasoning = nil
        }
        let counted = usage.inputTokens > 0 && usage.outputTokens > 0
        return UsagePayload(provider: usage.provider, modelId: usage.modelId, inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens, estimatedCostUSD: counted ? usage.estimatedCostUSD : nil,
            reasoningSetting: reasoning, ttftMs: usage.ttftMs, totalMs: usage.totalMs)
    }
}
