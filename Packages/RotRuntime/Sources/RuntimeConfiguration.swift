import RotBrain
import RotCore
import RotUI
import RotVoice
import Foundation
import Security
import ServiceManagement

/// Turns the choices in Settings into the brain's provider list.
enum ProviderPlan {
    static func configurations(for s: SettingsSnapshot, hasLocalModel: Bool) -> [ProviderConfig] {
        ProviderDefaults.defaultConfigurations().map { base in
            let model: String
            var enabled = base.enabled
            switch base.provider {
            case .gemini: model = s.geminiModel
            case .anthropic: model = s.anthropicModel
            case .openAI: model = s.openAIModel
            case .claudeCLI, .codexCLI:
                model = base.modelId
                enabled = s.cliBridgeEnabled
            case .localMLX:
                model = base.modelId
                enabled = s.localMLXEnabled && hasLocalModel
            case .openRouter, .groq, .cerebras: model = base.modelId
            }
            return ProviderConfig(
                id: base.id, provider: base.provider, modelId: model.isEmpty ? base.modelId : model,
                endpointOverride: base.endpointOverride, enabled: enabled, priority: base.priority,
                zeroDataRetention: base.zeroDataRetention, storeDisabled: base.storeDisabled,
                maxCostPerTurnUSD: base.maxCostPerTurnUSD
            )
        }
    }
}

extension HotkeyPreset {
    var profile: HotkeyProfile {
        let rightOption = HotkeyChord(modifiers: [.option], specificKeyCodes: [61])
        switch self {
        case .controlOption: return .standard
        case .optionSpace: return .optionSpace
        case .controlSpace: return .controlSpace
        case .rightOption:
            return HotkeyProfile(
                id: "right_option", displayName: title, askPTT: rightOption,
                textDoubleTap: HotkeyChord(modifiers: [.control], specificKeyCodes: [59, 62]),
                dictatePTT: HotkeyChord(modifiers: [.control, .function])
            )
        case .fnChord:
            return HotkeyProfile(
                id: "fn_control", displayName: title, askPTT: HotkeyChord(modifiers: [.control, .function]),
                textDoubleTap: HotkeyChord(modifiers: [.control], specificKeyCodes: [59, 62]),
                dictatePTT: rightOption
            )
        }
    }
}

enum LoginItem {
    /// Returns a message for the user when macOS refuses.
    static func set(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch {
            return "macOS didn't change the login item. Check System Settings → General → Login Items."
        }
    }
}

enum SigningHealth {
    static func describe() -> String {
        var code: SecCode?
        var fixed: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &fixed) == errSecSuccess, let fixed,
              SecCodeCopySigningInformation(fixed, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certificates = (info as? [CFString: Any])?[kSecCodeInfoCertificates] as? [SecCertificate],
              let leaf = certificates.first else {
            return "Not signed with a certificate. macOS will ask for permissions again after each rebuild."
        }
        return "Signed by \(SecCertificateCopySubjectSummary(leaf) as String? ?? "a local certificate"). Permissions survive rebuilds."
    }
}
