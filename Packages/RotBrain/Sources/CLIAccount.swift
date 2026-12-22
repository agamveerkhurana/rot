import RotCore
import RotPlatform
import Foundation

/// Which account a CLI is logged in to, as a one-way tag. It changes when the user switches account or logs out.
/// Nothing from the login file is kept, logged or sent.
public enum CLIAccount {
    public static func revision(for cli: CLIBridgeClient) -> String? {
        revision(engine: cli.engine, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func revision(engine: CLIBridgeEngine, home: URL) -> String? {
        let file = home.appendingPathComponent(engine == .claude ? ".claude.json" : ".codex/auth.json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let fields: [String?]
        switch engine {
        case .claude:
            let account = json["oauthAccount"] as? [String: Any]
            fields = [account?["accountUuid"] as? String, account?["organizationUuid"] as? String]
        case .codex:
            let account = (json["tokens"] as? [String: Any])?["account_id"] as? String
            fields = [account ?? json["OPENAI_API_KEY"] as? String]
        }
        guard let first = fields.first ?? nil, !first.isEmpty else { return nil }
        return SessionIdentity.tag(([engine.rawValue] + fields.map { $0 ?? "" }).joined(separator: ":"))
    }
}
