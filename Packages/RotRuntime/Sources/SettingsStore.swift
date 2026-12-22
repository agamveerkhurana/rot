import RotCore
import RotUI
import Foundation

public protocol SettingsStoring: Sendable {
    func load() throws -> SettingsSnapshot?
    func save(_ snapshot: SettingsSnapshot)
}

public struct DefaultsSettingsStore: SettingsStoring {
    private static let key = "settings.v1"
    private let suiteName: String?

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults { suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard }

    public func load() throws -> SettingsSnapshot? {
        guard let raw = defaults.object(forKey: Self.key) else { return nil }
        do {
            guard let data = raw as? Data,
                  let stored = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  stored["privacyMode"] != nil, stored["screenContext"] != nil,
                  stored["blockedApps"] is [String],
                  stored["schemaVersion"] == nil || stored["schemaVersion"] as? Int == 2 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let encoded = try JSONEncoder().encode(SettingsSnapshot())
            guard var fields = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            fields.merge(stored) { _, saved in saved }
            return try JSONDecoder().decode(SettingsSnapshot.self, from: JSONSerialization.data(withJSONObject: fields))
        } catch {
            throw AppError(code: .storageFailed,
                userMessage: "Saved privacy settings could not be read. They were left in place. Restore a valid copy before retrying.")
        }
    }

    public func save(_ snapshot: SettingsSnapshot) {
        guard let encoded = try? JSONEncoder().encode(snapshot),
              var fields = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { return }
        fields["schemaVersion"] = 2
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
