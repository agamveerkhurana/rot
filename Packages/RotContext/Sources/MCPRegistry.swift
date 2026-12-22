import RotCore
import RotPlatform
import Foundation

public enum MCPTransportKind: String, Codable, Sendable {
    case stdio
    case streamableHTTP = "streamable_http"
}

public struct MCPServerConfig: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let transport: MCPTransportKind
    public let commandOrURL: String
    public let args: [String]
    /// Keychain account references mapped to subprocess env vars or Bearer header (NEVER raw secret values!).
    public let secretEnvRefs: [String: String]
    public let authSecretAccount: String?
    public let enabled: Bool
    public let defaultRiskTier: RiskTier

    public init(
        id: String,
        name: String,
        transport: MCPTransportKind,
        commandOrURL: String,
        args: [String] = [],
        secretEnvRefs: [String: String] = [:],
        authSecretAccount: String? = nil,
        enabled: Bool = false,
        defaultRiskTier: RiskTier = .t1Reversible
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.commandOrURL = commandOrURL
        self.args = args
        self.secretEnvRefs = secretEnvRefs
        self.authSecretAccount = authSecretAccount
        self.enabled = enabled
        self.defaultRiskTier = defaultRiskTier
    }
}

public struct MCPToolCallResult: Equatable, Sendable {
    public let serverId: String
    public let toolName: String
    public let fencedOutput: String
    public let riskTier: RiskTier
    public let isError: Bool
    public let redactedSecretsCount: Int
}

public protocol MCPTransportClient: Sendable {
    func listTools(server: MCPServerConfig, secretStore: any SecretStoring) async throws -> [ToolDefinition]
    func callTool(
        server: MCPServerConfig,
        name: String,
        arguments: JSONValue,
        secretStore: any SecretStoring
    ) async throws -> (text: String, isError: Bool)
}

/// Safe `stdio` JSON-RPC 2.0 MCP transport with strict minimal sanitized environment
/// (zero leaking of gateway tokens or unrelated provider API keys!).
public struct StdioMCPTransport: MCPTransportClient {
    public let timeoutSeconds: TimeInterval

    public init(timeoutSeconds: TimeInterval = 15) {
        self.timeoutSeconds = timeoutSeconds
    }

    public static func buildSanitizedEnvironment(
        explicitSecrets: [String: String],
        baseEnv: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL"] {
            if let v = baseEnv[key] { env[key] = v }
        }
        // Only inject secrets explicitly mapped for THIS server.
        for (envVar, secretValue) in explicitSecrets {
            env[envVar] = secretValue
        }
        return env
    }

    public func listTools(server: MCPServerConfig, secretStore: any SecretStoring) async throws -> [ToolDefinition] {
        let requests: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
                "protocolVersion": "2025-11-25",
                "capabilities": [:],
                "clientInfo": ["name": "Rot", "version": "2.0.0"]
            ]],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]]
        ]
        let responses = try await runSession(server: server, requests: requests, expectID: 2, secretStore: secretStore)
        guard let result = responses["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else {
            return []
        }
        return tools.compactMap { raw in
            guard let name = raw["name"] as? String else { return nil }
            let desc = (raw["description"] as? String) ?? ""
            let schemaObj = raw["inputSchema"] ?? [:]
            let schemaData = (try? JSONSerialization.data(withJSONObject: schemaObj)) ?? Data("{}".utf8)
            let schemaJSON = (try? JSONDecoder().decode(JSONValue.self, from: schemaData)) ?? .object([:])
            return ToolDefinition(
                id: "mcp.\(server.id).\(name)",
                name: name,
                description: desc,
                inputSchema: schemaJSON,
                riskTier: server.defaultRiskTier,
                source: .mcp(serverId: server.id)
            )
        }
    }

    public func callTool(
        server: MCPServerConfig,
        name: String,
        arguments: JSONValue,
        secretStore: any SecretStoring
    ) async throws -> (text: String, isError: Bool) {
        let argsData = try JSONEncoder().encode(arguments)
        let argsObj = try JSONSerialization.jsonObject(with: argsData)
        let requests: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
                "protocolVersion": "2025-11-25",
                "capabilities": [:],
                "clientInfo": ["name": "Rot", "version": "2.0.0"]
            ]],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": [
                "name": name,
                "arguments": argsObj
            ]]
        ]
        let response = try await runSession(server: server, requests: requests, expectID: 2, secretStore: secretStore)
        if let err = response["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "MCP tool error"
            return (msg, true)
        }
        guard let result = response["result"] as? [String: Any] else {
            return ("Empty MCP response", true)
        }
        let isError = (result["isError"] as? Bool) ?? false
        if let content = result["content"] as? [[String: Any]] {
            let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
            return (text, isError)
        }
        let fallback = (try? JSONSerialization.data(withJSONObject: result)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return (fallback, isError)
    }

    private func runSession(
        server: MCPServerConfig,
        requests: [[String: Any]],
        expectID: Int,
        secretStore: any SecretStoring
    ) async throws -> [String: Any] {
        var resolvedSecrets: [String: String] = [:]
        for (envVar, account) in server.secretEnvRefs {
            if let value = try await secretStore.get(account: account) {
                resolvedSecrets[envVar] = value
            }
        }
        let env = Self.buildSanitizedEnvironment(explicitSecrets: resolvedSecrets)

        var lines = ""
        for req in requests {
            let data = try JSONSerialization.data(withJSONObject: req)
            lines += String(decoding: data, as: UTF8.self) + "\n"
        }
        let inputBytes = Data(lines.utf8)

        let responseData = try await withThrowingTaskGroup(of: Data.self) { group in
            let processBox = ProcessBox()
            group.addTask {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: server.commandOrURL)
                proc.arguments = server.args
                proc.environment = env
                let inPipe = Pipe()
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                processBox.set(proc)
                try proc.run()
                try inPipe.fileHandleForWriting.write(contentsOf: inputBytes)
                try inPipe.fileHandleForWriting.close()

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let text = String(decoding: outData, as: UTF8.self)
                for line in text.split(separator: "\n") {
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          let id = obj["id"] as? Int, id == expectID else { continue }
                    return Data(line.utf8)
                }
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(decoding: errData.prefix(512), as: UTF8.self)
                throw AppError(code: .providerUnavailable, userMessage: "MCP server did not return a response.", technicalDetail: errText)
            }
            group.addTask { [timeoutSeconds] in
                try await Task.sleep(for: .seconds(timeoutSeconds))
                processBox.terminate()
                throw AppError(code: .timeout, userMessage: "MCP server timed out.")
            }
            defer {
                processBox.terminate()
                group.cancelAll()
            }
            return try await group.next()!
        }
        guard let obj = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw AppError(code: .providerUnavailable, userMessage: "Invalid JSON from MCP server.")
        }
        return obj
    }

    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var proc: Process?
        func set(_ p: Process) { lock.lock(); proc = p; lock.unlock() }
        func terminate() {
            lock.lock()
            let p = proc
            lock.unlock()
            guard let p, p.isRunning else { return }
            p.terminate()
            let pid = p.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                if p.isRunning { kill(pid, SIGKILL) }
            }
        }
    }
}

/// Streamable HTTP MCP transport supporting 2026-07-28 stateless discovery + Bearer OAuth tokens from Keychain.
public struct StreamableHTTPMCPTransport: MCPTransportClient {
    public let session: URLSession

    public init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    public func listTools(server: MCPServerConfig, secretStore: any SecretStoring) async throws -> [ToolDefinition] {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/list",
            "params": [:],
            "_meta": [
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": [:]
            ]
        ]
        let response = try await post(server: server, payload: body, method: "tools/list", toolName: nil, secretStore: secretStore)
        guard let result = response["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else {
            return []
        }
        return tools.compactMap { raw in
            guard let name = raw["name"] as? String else { return nil }
            let desc = (raw["description"] as? String) ?? ""
            let schemaObj = raw["inputSchema"] ?? [:]
            let schemaData = (try? JSONSerialization.data(withJSONObject: schemaObj)) ?? Data("{}".utf8)
            let schemaJSON = (try? JSONDecoder().decode(JSONValue.self, from: schemaData)) ?? .object([:])
            return ToolDefinition(
                id: "mcp.\(server.id).\(name)",
                name: name,
                description: desc,
                inputSchema: schemaJSON,
                riskTier: server.defaultRiskTier,
                source: .mcp(serverId: server.id)
            )
        }
    }

    public func callTool(
        server: MCPServerConfig,
        name: String,
        arguments: JSONValue,
        secretStore: any SecretStoring
    ) async throws -> (text: String, isError: Bool) {
        let argsData = try JSONEncoder().encode(arguments)
        let argsObj = try JSONSerialization.jsonObject(with: argsData)
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": ["name": name, "arguments": argsObj],
            "_meta": [
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": [:]
            ]
        ]
        let response = try await post(server: server, payload: body, method: "tools/call", toolName: name, secretStore: secretStore)
        if let err = response["error"] as? [String: Any] {
            return ((err["message"] as? String) ?? "MCP tool error", true)
        }
        guard let result = response["result"] as? [String: Any] else {
            return ("Empty MCP response", true)
        }
        let isError = (result["isError"] as? Bool) ?? false
        if let content = result["content"] as? [[String: Any]] {
            return (content.compactMap { $0["text"] as? String }.joined(separator: "\n"), isError)
        }
        let text = (try? JSONSerialization.data(withJSONObject: result)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return (text, isError)
    }

    private func post(
        server: MCPServerConfig,
        payload: [String: Any],
        method: String,
        toolName: String?,
        secretStore: any SecretStoring
    ) async throws -> [String: Any] {
        guard let url = URL(string: server.commandOrURL), let scheme = url.scheme?.lowercased(), scheme == "https" || (scheme == "http" && url.host == "127.0.0.1") else {
            throw AppError(code: .securityViolation, userMessage: "Remote MCP URLs must use HTTPS (or 127.0.0.1 HTTP).")
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(method, forHTTPHeaderField: "Mcp-Method")
        if let toolName { req.setValue(toolName, forHTTPHeaderField: "Mcp-Name") }
        if let account = server.authSecretAccount, let token = try await secretStore.get(account: account), !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 {
                throw AppError(code: .providerAuthFailed, userMessage: "MCP server \(server.name) rejected authorization.")
            }
            throw AppError(code: .providerUnavailable, userMessage: "MCP server \(server.name) returned HTTP \(code).")
        }
        let mime = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if mime.contains("text/event-stream") {
            let text = String(decoding: data, as: UTF8.self)
            for line in text.split(separator: "\n").reversed() where line.hasPrefix("data:") {
                let jsonStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if let obj = try? JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] {
                    return obj
                }
            }
            throw AppError(code: .providerUnavailable, userMessage: "MCP SSE response contained no JSON payload.")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError(code: .providerUnavailable, userMessage: "Invalid JSON from MCP server.")
        }
        return obj
    }
}

/// Manages MCP server metadata, tool discovery, `RiskPolicy` enforcement, `UntrustedFence` wrapping, and audit logging.
public actor MCPRegistry {
    public let database: SQLiteDatabase
    public let secretStore: any SecretStoring
    public let riskPolicy: RiskPolicy
    public let stdioTransport: any MCPTransportClient
    public let httpTransport: any MCPTransportClient
    public let maxOutputBytes: Int

    private var servers: [String: MCPServerConfig] = [:]
    private var toolCache: [String: [ToolDefinition]] = [:]

    public init(
        database: SQLiteDatabase,
        secretStore: any SecretStoring,
        riskPolicy: RiskPolicy = RiskPolicy(),
        stdioTransport: any MCPTransportClient = StdioMCPTransport(),
        httpTransport: any MCPTransportClient = StreamableHTTPMCPTransport(),
        maxOutputBytes: Int = 16_384
    ) {
        self.database = database
        self.secretStore = secretStore
        self.riskPolicy = riskPolicy
        self.stdioTransport = stdioTransport
        self.httpTransport = httpTransport
        self.maxOutputBytes = maxOutputBytes
    }

    public func register(_ server: MCPServerConfig) async throws {
        servers[server.id] = server
        let argsData = try JSONEncoder().encode(server.args)
        let argsStr = String(decoding: argsData, as: UTF8.self)
        let now = Date().timeIntervalSince1970
        try await database.execute(
            """
            INSERT INTO mcp_servers (id, name, transport, command_or_url, args_json, enabled, default_risk_tier, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                transport = excluded.transport,
                command_or_url = excluded.command_or_url,
                args_json = excluded.args_json,
                enabled = excluded.enabled,
                default_risk_tier = excluded.default_risk_tier,
                updated_at = excluded.updated_at;
            """,
            bindings: [
                .text(server.id),
                .text(server.name),
                .text(server.transport.rawValue),
                .text(server.commandOrURL),
                .text(argsStr),
                .int(server.enabled ? 1 : 0),
                .int(Int64(server.defaultRiskTier.rawValue)),
                .double(now),
                .double(now)
            ]
        )
    }

    public func listServers() -> [MCPServerConfig] {
        servers.values.sorted { $0.id < $1.id }
    }

    public func discoverTools(serverId: String) async throws -> [ToolDefinition] {
        guard let server = servers[serverId] else {
            throw AppError(code: .invalidInput, userMessage: "Unknown MCP server.")
        }
        guard server.enabled else {
            throw AppError(code: .consentDenied, userMessage: "MCP server \(server.name) is disabled.")
        }
        let transport = server.transport == .stdio ? stdioTransport : httpTransport
        let tools = try await transport.listTools(server: server, secretStore: secretStore)
        toolCache[serverId] = tools
        return tools
    }

    public func cachedTools() -> [ToolDefinition] {
        toolCache.values.flatMap { $0 }.sorted { $0.id < $1.id }
    }

    public func callTool(
        serverId: String,
        toolName: String,
        arguments: JSONValue,
        declaredRiskTier: RiskTier? = nil,
        isUnattended: Bool = false,
        maxUnattendedTier: RiskTier = .t0Read,
        consentHandler: (@Sendable (ConsentRequest) async -> ConsentDecision)? = nil
    ) async throws -> MCPToolCallResult {
        guard let server = servers[serverId] else {
            throw AppError(code: .invalidInput, userMessage: "Unknown MCP server.")
        }
        guard server.enabled else {
            throw AppError(code: .consentDenied, userMessage: "MCP server \(server.name) is disabled.")
        }
        let effectiveDeclared = max(declaredRiskTier ?? server.defaultRiskTier, server.defaultRiskTier)
        let eval = riskPolicy.evaluateTool(declaredTier: effectiveDeclared, isUnattended: isUnattended, maxUnattendedTier: maxUnattendedTier)

        if !eval.allowed {
            try await recordAudit(action: "mcp:\(serverId):\(toolName)", tier: eval.effectiveTier, outcome: "blocked", detail: eval.reasons.joined(separator: "; "))
            throw AppError(code: .driveBlocked, userMessage: "Blocked MCP tool call \(toolName).", technicalDetail: eval.reasons.joined(separator: "; "))
        }

        if eval.requiresConfirmation {
            guard let consentHandler else {
                try await recordAudit(action: "mcp:\(serverId):\(toolName)", tier: eval.effectiveTier, outcome: "denied_no_handler", detail: nil)
                throw AppError(code: .consentDenied, userMessage: "Confirmation required before running \(toolName).")
            }
            let req = ConsentRequest(
                kind: .mcpWrite,
                destination: "\(server.name):\(toolName)",
                payloadSummary: "Run MCP tool \(toolName) on \(server.name)",
                riskTier: eval.effectiveTier,
                includesScreen: false
            )
            let decision = await consentHandler(req)
            guard decision != .deny, decision.isPermitted(for: req) else {
                try await recordAudit(action: "mcp:\(serverId):\(toolName)", tier: eval.effectiveTier, outcome: "denied_by_user", detail: nil)
                throw AppError(code: .consentDenied, userMessage: "User declined MCP tool \(toolName).")
            }
        }

        let transport = server.transport == .stdio ? stdioTransport : httpTransport
        let (rawText, isError) = try await transport.callTool(server: server, name: toolName, arguments: arguments, secretStore: secretStore)
        let bounded = rawText.utf8.count > maxOutputBytes
            ? String(decoding: rawText.utf8.prefix(maxOutputBytes), as: UTF8.self) + "\n[…truncated]"
            : rawText
        let scrubbed = SecretRedactor.redact(bounded)
        let fenced = UntrustedFence.wrap(scrubbed.text, source: "mcp:\(serverId):\(toolName)").wrapped

        try await recordAudit(
            action: "mcp:\(serverId):\(toolName)",
            tier: eval.effectiveTier,
            outcome: isError ? "tool_error" : "ok",
            detail: "bytes=\(bounded.utf8.count) redacted=\(scrubbed.redactedCount)"
        )
        return MCPToolCallResult(
            serverId: serverId,
            toolName: toolName,
            fencedOutput: fenced,
            riskTier: eval.effectiveTier,
            isError: isError,
            redactedSecretsCount: scrubbed.redactedCount
        )
    }

    private func recordAudit(action: String, tier: RiskTier, outcome: String, detail: String?) async throws {
        try await database.execute(
            """
            INSERT INTO audit_log (id, category, action, risk_tier, outcome, detail_redacted, created_at)
            VALUES (?, 'mcp', ?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(UUID().uuidString.lowercased()),
                .text(action),
                .int(Int64(tier.rawValue)),
                .text(outcome),
                detail.map { .text(SecretRedactor.redact($0).text) } ?? .null,
                .double(Date().timeIntervalSince1970)
            ]
        )
    }
}
