import RotCore
import Foundation

/// The saved form of Settings. Never contains keys: those live only in the Keychain.
public struct SettingsSnapshot: Codable, Equatable, Sendable {
    public var displayStyle = RotDisplayStyle.auto.rawValue
    public var appearance = RotAppearance.system.rawValue
    public var soundEffectsEnabled = true
    public var launchAtLogin = false
    public var privacyMode = PrivacyMode.localOnly
    public var screenContext = ScreenContextMode.current
    public var stealthMode = true
    public var geminiModel = "gemini-helium"
    public var anthropicModel = "claude-sonnet-5-5"
    public var openAIModel = "gpt-6-luna"
    public var cliBridgeEnabled = false
    public var localMLXEnabled = false
    public var hotkeyPreset = HotkeyPreset.controlOption.rawValue
    public var speechSpeed = 1.0
    public var bargeInEnabled = true
    public var blockedApps: [String] = []
    public var clipboardOptIn = false
    public var driveEnabled = false
    public var mouseNudgePoints = 18.0
    public var onboardingComplete = false
    /// Set once the CLIs and local model found on this Mac have been switched on, so turning one off later sticks.
    /// Optional because settings saved before this existed must still load.
    public var foundConnections: Bool?
    public var speakReplies: Bool?
    public var voiceName: String?
    public var voiceInterrupts: Bool?
    /// Nil until the user chooses, which means Claude.
    public var liveBrain: LiveBrain?

    public init() {}
}

extension SettingsViewModel {
    public var snapshot: SettingsSnapshot {
        var s = SettingsSnapshot()
        s.displayStyle = displayStyle.rawValue
        s.appearance = appearance.rawValue
        s.soundEffectsEnabled = soundEffectsEnabled
        s.launchAtLogin = launchAtLogin
        s.privacyMode = privacyMode
        s.screenContext = defaultScreenContext
        s.stealthMode = stealthMode
        s.geminiModel = geminiModel
        s.anthropicModel = anthropicModel
        s.openAIModel = openAIModel
        s.cliBridgeEnabled = cliBridgeEnabled
        s.localMLXEnabled = localMLXEnabled
        s.hotkeyPreset = hotkeyPreset.rawValue
        s.speechSpeed = speechSpeed
        s.bargeInEnabled = bargeInEnabled
        s.blockedApps = blockedApps
        s.clipboardOptIn = clipboardOptIn
        s.driveEnabled = BuildFeatures.drive && driveEnabled
        s.mouseNudgePoints = mouseNudgePoints
        s.onboardingComplete = onboardingComplete
        s.foundConnections = foundConnections
        s.speakReplies = speakReplies
        s.voiceName = voiceName
        s.voiceInterrupts = voiceInterrupts
        s.liveBrain = liveBrain
        return s
    }

    public func restore(_ s: SettingsSnapshot) {
        displayStyle = RotDisplayStyle(rawValue: s.displayStyle) ?? .auto
        appearance = RotAppearance(rawValue: s.appearance) ?? .system
        soundEffectsEnabled = s.soundEffectsEnabled
        launchAtLogin = s.launchAtLogin
        privacyMode = s.privacyMode
        defaultScreenContext = s.screenContext
        stealthMode = s.stealthMode
        geminiModel = s.geminiModel
        anthropicModel = s.anthropicModel
        openAIModel = s.openAIModel
        cliBridgeEnabled = s.cliBridgeEnabled
        localMLXEnabled = s.localMLXEnabled
        hotkeyPreset = HotkeyPreset(rawValue: s.hotkeyPreset) ?? .controlOption
        speechSpeed = s.speechSpeed
        bargeInEnabled = s.bargeInEnabled
        blockedApps = Array(Self.alwaysBlockedApps.union(s.blockedApps)).sorted()
        clipboardOptIn = s.clipboardOptIn
        driveEnabled = BuildFeatures.drive && s.driveEnabled
        mouseNudgePoints = s.mouseNudgePoints
        onboardingComplete = s.onboardingComplete
        foundConnections = s.foundConnections
        speakReplies = s.speakReplies ?? true
        voiceName = s.voiceName ?? "F1"
        voiceInterrupts = s.voiceInterrupts ?? false
        liveBrain = s.liveBrain ?? .claude
    }
}
