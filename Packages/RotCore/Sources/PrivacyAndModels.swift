import Foundation

public enum PrivacyMode: String, Codable, CaseIterable, Sendable {
    case localOnly = "local_only"
    case perTurnConfirm = "per_turn_confirm"
    case cloudFast = "cloud_fast"
}

public enum ModelRole: String, Codable, CaseIterable, Sendable {
    case fast
    case visionPoint = "vision_point"
    case drive
    case research
    case localFallback = "local_fallback"
}

public enum ProviderKind: String, Codable, CaseIterable, Sendable {
    case openAI = "openai"
    case anthropic
    case gemini
    case openRouter = "openrouter"
    case groq
    case cerebras
    case codexCLI = "codex_cli"
    case claudeCLI = "claude_cli"
    case localMLX = "local_mlx"
}

public struct ProviderConfig: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let provider: ProviderKind
    public let modelId: String
    public let endpointOverride: String?
    public let enabled: Bool
    public let priority: Int
    public let zeroDataRetention: Bool
    public let storeDisabled: Bool
    public let maxCostPerTurnUSD: Double?

    public init(
        id: String = UUID().uuidString.lowercased(),
        provider: ProviderKind,
        modelId: String,
        endpointOverride: String? = nil,
        enabled: Bool = true,
        priority: Int = 100,
        zeroDataRetention: Bool = true,
        storeDisabled: Bool = true,
        maxCostPerTurnUSD: Double? = nil
    ) {
        self.id = id
        self.provider = provider
        self.modelId = modelId
        self.endpointOverride = endpointOverride
        self.enabled = enabled
        self.priority = priority
        self.zeroDataRetention = zeroDataRetention
        self.storeDisabled = storeDisabled
        self.maxCostPerTurnUSD = maxCostPerTurnUSD
    }
}

public enum ToolSource: Codable, Equatable, Sendable {
    case builtin
    case mcp(serverId: String)
    case skill(id: String)
}

public struct ToolDefinition: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let description: String
    public let inputSchema: JSONValue
    public let riskTier: RiskTier
    public let source: ToolSource

    public init(
        id: String? = nil,
        name: String,
        description: String,
        inputSchema: JSONValue,
        riskTier: RiskTier = .t0Read,
        source: ToolSource = .builtin
    ) {
        self.id = id ?? name
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.riskTier = riskTier
        self.source = source
    }
}

public enum ConsentKind: String, Codable, Sendable {
    case cloudShare = "cloud_share"
    case driveAction = "drive_action"
    case driveBatch = "drive_batch"
    case mcpWrite = "mcp_write"
    case cliBridge = "cli_bridge"
}

public struct SharingDetails: Codable, Equatable, Sendable {
    public let operation: String
    public let files: [String]
    public let context: [String]
    public let memory: [String]
    public let screen: String

    public init(operation: String, files: [String], context: [String], memory: [String], screen: String) {
        self.operation = operation
        self.files = files
        self.context = context
        self.memory = memory
        self.screen = screen
    }
}

public struct ConsentRequest: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let turnId: TurnID?
    public let kind: ConsentKind
    public let destination: String
    public let payloadSummary: String
    public let sharingDetails: SharingDetails?
    public let riskTier: RiskTier
    public let includesScreen: Bool
    /// Opaque, process-local identity for the exact disclosed payload and destination.
    public let scopeID: String?
    public let createdAt: Date
    public let expiresAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        turnId: TurnID? = nil,
        kind: ConsentKind,
        destination: String,
        payloadSummary: String,
        sharingDetails: SharingDetails? = nil,
        riskTier: RiskTier,
        includesScreen: Bool,
        scopeID: String? = nil,
        createdAt: Date = Date(),
        ttlSeconds: TimeInterval = 120
    ) {
        self.id = id
        self.turnId = turnId
        self.kind = kind
        self.destination = destination
        self.payloadSummary = payloadSummary
        self.sharingDetails = sharingDetails
        self.riskTier = riskTier
        self.includesScreen = includesScreen
        self.scopeID = scopeID
        self.createdAt = createdAt
        self.expiresAt = createdAt.addingTimeInterval(ttlSeconds)
    }

    public var hasDisclosure: Bool {
        let values = [destination, payloadSummary] + (sharingDetails.map {
            [$0.operation, $0.screen] + $0.files + $0.memory + $0.context
        } ?? [])
        return values.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    public var allowsSessionApproval: Bool {
        riskTier < .t2Sensitive && kind != .cliBridge && scopeID?.isEmpty == false
    }
}

public enum ConsentDecision: String, Codable, Sendable {
    case allowOnce = "allow_once"
    case deny
    case allowForSession = "allow_for_session"

    public func isPermitted(for request: ConsentRequest) -> Bool {
        if self == .allowForSession {
            return request.allowsSessionApproval
        }
        return true
    }
}
