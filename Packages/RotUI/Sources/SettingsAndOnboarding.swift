import AppKit
import ApplicationServices
import AVFoundation
import RotBrain
import RotContext
import RotCore
import RotPlatform
import SwiftUI

public enum SettingsPane: String, CaseIterable, Identifiable, Sendable {
    case general
    case models
    case voiceHotkeys = "voice_hotkeys"
    case screenPrivacy = "screen_privacy"
    case memory
    case skillsMCP = "skills_mcp"
    case diagnostics

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: "General"
        case .models: "Models & Keys"
        case .voiceHotkeys: "Voice & Hotkeys"
        case .screenPrivacy: "Screen & Privacy"
        case .memory: "Memory"
        case .skillsMCP: "Skills & MCP"
        case .diagnostics: "Diagnostics & Permissions"
        }
    }

    public var symbol: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .models: "cpu"
        case .voiceHotkeys: "waveform"
        case .screenPrivacy: "lock.shield"
        case .memory: "brain.head.profile"
        case .skillsMCP: "puzzlepiece.extension"
        case .diagnostics: "stethoscope"
        }
    }
}

public enum HotkeyPreset: String, CaseIterable, Identifiable, Sendable {
    case controlOption = "ctrl_option"
    case rightOption = "right_option"
    case optionSpace = "option_space"
    case fnChord = "fn_chord"
    case controlSpace = "control_space"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .controlOption: "Control + Option (default)"
        case .rightOption: "Right Option"
        case .optionSpace: "Option + Space (requires Accessibility tap)"
        case .fnChord: "Fn + Control"
        case .controlSpace: "Control + Space"
        }
    }
}

@MainActor
public final class SettingsViewModel: ObservableObject {
    @Published public var selectedPane: SettingsPane = .general
    @Published public var displayStyle: RotDisplayStyle = .auto
    @Published public var appearance: RotAppearance = .system
    @Published public var soundEffectsEnabled = true
    @Published public var launchAtLogin = false
    @Published public var privacyMode: PrivacyMode = .localOnly
    @Published public var defaultScreenContext: ScreenContextMode = .current
    @Published public var stealthMode = true

    // Editable Dec 2026 default model IDs (C7) — stored cleanly without secrets in UserDefaults.
    @Published public var geminiModel = "gemini-helium"
    @Published public var anthropicModel = "claude-sonnet-5-5"
    @Published public var openAIModel = "gpt-6-luna"
    @Published public var cliBridgeEnabled = false
    @Published public var localMLXEnabled = false
    /// Who answers when the user talks to Rot.
    @Published public var liveBrain: LiveBrain = .claude

    // Key status (booleans ONLY — never hold raw keys in published strings after save!).
    @Published public var configuredKeys: Set<String> = []
    @Published public var problems: [SettingsPane: String] = [:]
    @Published public private(set) var keySaveMessage = ""
    @Published public private(set) var pendingKeys: Set<String> = []
    private var keyRevision = 0

    // Voice & Hotkeys (C6 & C8: 0 MB default, explicit coexistence choice, never silent Ctrl+Shift!).
    @Published public var hotkeyPreset: HotkeyPreset = .controlOption
    @Published public var optInLocalVoicePack = false
    @Published public var speechSpeed: Double = 1.0
    @Published public var bargeInEnabled = true
    @Published public var speakReplies = true
    /// Off: only the shortcut interrupts, whatever the microphone hears.
    @Published public var voiceInterrupts = false
    @Published public var hasTranscriber = false
    @Published public var voiceName = "F1"
    /// Empty when the natural voice has not been downloaded.
    @Published public var naturalVoices: [String] = []
    public var onPreviewVoice: (() -> Void)?

    // Privacy blocklist & memory (defensively normalized to lowercase per #45 RotCore bug note).
    @Published public var blockedApps: [String] = Array(Set(RiskPolicy.defaultBlockedBundleIDs.map { $0.lowercased() })).sorted()
    @Published public var newBlockedApp = ""
    public static let alwaysBlockedApps = Set(RiskPolicy.defaultBlockedBundleIDs.map { $0.lowercased() })
    @Published public var clipboardOptIn = false
    @Published public var driveEnabled = false
    @Published public var mouseNudgePoints: Double = 18

    // Diagnostics & Permissions.
    @Published public var signingHealth = "Checking signing identity…"
    @Published public var onboardingComplete = false
    @Published public var installedSkills: [SkillSummary] = []
    @Published public var foundConnections: Bool?
    /// Names of the connections on this Mac that need no key, such as "Claude CLI".
    @Published public var availableConnections: [String] = []

    private let secretStore: any SecretStoring
    public var onForgetLast5Minutes: (() -> Void)?
    public var onExportData: (() -> Void)?
    public var onSettingsChanged: (() -> Void)?

    public init(secretStore: any SecretStoring = KeychainVault()) {
        self.secretStore = secretStore
    }

    /// The exact Keychain accounts the brain and web search read. Never spell these out again here.
    static let keyAccounts: [String] = ProviderKind.allCases.compactMap(ProviderDefaults.secretAccount(for:))
        + WebSearchBackend.allCases.map(WebResearchService.keychainAccount(for:))

    public func hasKey(for provider: ProviderKind) -> Bool {
        ProviderDefaults.secretAccount(for: provider).map(configuredKeys.contains) ?? false
    }

    public func refreshKeyStatus() async {
        let revision = keyRevision
        var found = Set<String>()
        for account in Self.keyAccounts {
            if await secretStore.contains(account: account) {
                found.insert(account)
            }
        }
        guard revision == keyRevision, pendingKeys.isEmpty else { return }
        configuredKeys = found
    }

    public func saveKey(account: String, secret: String) async {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, pendingKeys.insert(account).inserted else { return }
        defer { pendingKeys.remove(account); keyRevision += 1 }
        keySaveMessage = ""
        problems[.models] = nil
        do {
            try await secretStore.set(account: account, secret: trimmed)
            configuredKeys.insert(account)
            keySaveMessage = "Saved securely in Keychain."
            if privacyMode == .localOnly, ProviderKind.allCases.contains(where: { ProviderDefaults.secretAccount(for: $0) == account }) {
                keySaveMessage += " Local Only is still on. Choose a sharing mode in Screen & Privacy to use this key."
            }
        } catch {
            problems[.models] = "Could not save the key. Check Keychain access and try again."
        }
    }

    public func deleteKey(account: String) async {
        guard pendingKeys.insert(account).inserted else { return }
        defer { pendingKeys.remove(account); keyRevision += 1 }
        keySaveMessage = ""
        problems[.models] = nil
        do {
            try await secretStore.delete(account: account)
            configuredKeys.remove(account)
            keySaveMessage = "Removed from Keychain."
        } catch {
            problems[.models] = "Could not remove the key. Check Keychain access and try again."
        }
    }

    public func addBlockedApp() {
        let trimmed = newBlockedApp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !blockedApps.contains(trimmed) else { return }
        blockedApps.append(trimmed)
        blockedApps.sort()
        newBlockedApp = ""
    }
}

/// Manages the single-app native Settings & Onboarding windows, retiring `Rot Brain.app`!
/// Lazily switches activation policy to `.regular` only while visible, restoring `.accessory` on close.
@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    public let model: SettingsViewModel
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?

    public init(model: SettingsViewModel) {
        self.model = model
        super.init()
    }

    public func showSettings(pane: SettingsPane? = nil) {
        if let pane { model.selectedPane = pane }
        if settingsWindow == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 840, height: 580),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            w.title = "Rot Settings"
            w.titlebarAppearsTransparent = true
            w.sharingType = .none
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: SettingsView(model: model))
            w.center()
            settingsWindow = w
        }
        if !RotWindowPolicy.isHeadless { NSApp.setActivationPolicy(.regular) }
        settingsWindow?.rotOrderFront(makeKey: true)
        if !RotWindowPolicy.isHeadless { NSApp.activate(ignoringOtherApps: true) }
        Task { await model.refreshKeyStatus() }
    }

    public func showOnboarding() {
        if onboardingWindow == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 600),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            w.title = "Welcome to Rot"
            w.titlebarAppearsTransparent = true
            w.sharingType = .none
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: OnboardingView(model: model) { [weak self] in
                self?.model.onboardingComplete = true
                self?.onboardingWindow?.close()
            })
            w.center()
            onboardingWindow = w
        }
        NSApp.setActivationPolicy(.regular)
        onboardingWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        let otherSettingsVisible = (closing !== settingsWindow) && (settingsWindow?.isVisible == true)
        let otherOnboardingVisible = (closing !== onboardingWindow) && (onboardingWindow?.isVisible == true)
        if !otherSettingsVisible && !otherOnboardingVisible {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

public struct SettingsView: View {
    @ObservedObject public var model: SettingsViewModel
    @State private var keyDrafts: [String: String] = [:]

    public init(model: SettingsViewModel) {
        self.model = model
    }

    public var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: $model.selectedPane) { pane in
                Label(pane.title, systemImage: pane.symbol).tag(pane)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let problem = model.problems[model.selectedPane] {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(RotColors.statusError)
                    }
                    paneContent
                }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 760, minHeight: 500)
        .preferredColorScheme(model.appearance.colorScheme)
    }

    @ViewBuilder
    private var paneContent: some View {
        switch model.selectedPane {
        case .general:
            Form {
                Picker("Display style", selection: $model.displayStyle) {
                    ForEach(RotDisplayStyle.allCases) { Text($0.title).tag($0) }
                }
                Picker("Appearance", selection: $model.appearance) {
                    ForEach(RotAppearance.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Subtle sound effects", isOn: $model.soundEffectsEnabled)
                Toggle("Launch at login", isOn: $model.launchAtLogin)
                LabeledContent("Closing this window leaves Rot running.") {
                    Button("Quit Rot") { NSApp.terminate(nil) }
                }
                if BuildFeatures.drive {
                    Section {
                        Toggle("Let Rot click and type for you", isOn: $model.driveEnabled)
                    } footer: {
                        Text("Rot asks before each task, and again before sending, buying or deleting. Move the mouse or press Escape to pause it. Control–Option–Escape stops it.")
                    }
                }
            }
            .formStyle(.grouped)
        case .models:
            VStack(alignment: .leading, spacing: 16) {
                Text("Who You Talk To").font(RotType.displayTitle)
                BrainPicker(model: model)
                Divider()
                Text("Models & API Keys").font(RotType.displayTitle)
                if !model.availableConnections.isEmpty {
                    Label("Found on this Mac: \(model.availableConnections.joined(separator: ", ")). No key needed.", systemImage: "checkmark.circle.fill")
                        .font(RotType.cardBody).foregroundStyle(RotColors.statusLocal)
                }
                Text("Keys are stored only in macOS Keychain — never in plaintext files.")
                    .font(RotType.chip).foregroundStyle(RotColors.inkSecondary)

                keyRow(title: "OpenRouter (1-key multi-model)", account: ProviderDefaults.secretAccount(for: .openRouter) ?? "")
                keyRow(title: "Google Gemini", account: ProviderDefaults.secretAccount(for: .gemini) ?? "")
                keyRow(title: "Anthropic Claude", account: ProviderDefaults.secretAccount(for: .anthropic) ?? "")
                keyRow(title: "OpenAI", account: ProviderDefaults.secretAccount(for: .openAI) ?? "")
                keyRow(title: "Tavily (web search)", account: WebResearchService.keychainAccount(for: .tavily))
                keyRow(title: "Brave (web search)", account: WebResearchService.keychainAccount(for: .brave))

                if !model.keySaveMessage.isEmpty {
                    Text(verbatim: model.keySaveMessage).font(RotType.chip).foregroundStyle(RotColors.statusLocal)
                }

                Divider()
                Form {
                    TextField("Gemini default", text: $model.geminiModel)
                    TextField("Anthropic default", text: $model.anthropicModel)
                    TextField("OpenAI default", text: $model.openAIModel)
                    Toggle("Detect Claude and Codex CLI installations", isOn: $model.cliBridgeEnabled)
                    Text("CLI requests are paused until the active login can be verified.").font(RotType.chip)
                    if model.availableConnections.contains("local model") {
                        Toggle("Use the model on this Mac (offline, slower)", isOn: $model.localMLXEnabled)
                    }
                }
                .formStyle(.grouped)
            }
        case .voiceHotkeys:
            Form {
                Picker("Push-to-talk hotkey", selection: $model.hotkeyPreset) {
                    ForEach(HotkeyPreset.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Speak replies aloud", isOn: $model.speakReplies)
                if !model.naturalVoices.isEmpty {
                    Picker("Voice", selection: $model.voiceName) {
                        ForEach(model.naturalVoices, id: \.self) { name in
                            Text("\(name.hasPrefix("F") ? "Female" : "Male") \(name.dropFirst())").tag(name)
                        }
                    }
                    Button("Hear this voice") { model.onPreviewVoice?() }
                }
                Toggle("Let my voice interrupt Rot", isOn: $model.voiceInterrupts)
                Text(model.voiceInterrupts ? "Talking over Rot stops it. So does your shortcut."
                    : "While Rot talks or works, only your shortcut interrupts it.")
                    .font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
                Slider(value: $model.speechSpeed, in: 0.75...1.75, step: 0.05) {
                    Text("Speech speed: \(model.speechSpeed, specifier: "%.2f")×")
                }
                Text(model.naturalVoices.isEmpty
                    ? "Voice uses the speech engines built into macOS. Nothing to download."
                    : "Speech is made on this Mac by Supertonic 3. Listening uses \(model.hasTranscriber ? "Parakeet, also on this Mac" : "the recogniser built into macOS"). Neither sends sound anywhere.")
                    .font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
            }
            .formStyle(.grouped)
        case .screenPrivacy:
            VStack(alignment: .leading, spacing: 14) {
                Form {
                    Picker("Privacy mode", selection: $model.privacyMode) {
                        Text("Local Only").tag(PrivacyMode.localOnly)
                        Text("Per-Turn Confirm").tag(PrivacyMode.perTurnConfirm)
                        Text("Cloud Fast").tag(PrivacyMode.cloudFast)
                    }
                    Picker("Default screen context", selection: $model.defaultScreenContext) {
                        Text("Current").tag(ScreenContextMode.current)
                        Text("Cached").tag(ScreenContextMode.cached)
                        Text("Off").tag(ScreenContextMode.off)
                    }
                    Toggle("Request capture exclusion for the notch", isOn: $model.stealthMode)
                    Toggle("Clipboard context (ConcealedType scrubbed)", isOn: $model.clipboardOptIn)
                }
                .formStyle(.grouped)

                Text("Sensitive App Blocklist").font(RotType.cardHeading)
                HStack {
                    TextField("Bundle ID (e.g. com.example.bank)", text: $model.newBlockedApp)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") { model.addBlockedApp() }
                }
                ForEach(model.blockedApps, id: \.self) { id in
                    HStack {
                        Text(verbatim: id).font(.system(.caption, design: .monospaced))
                        Spacer()
                        if SettingsViewModel.alwaysBlockedApps.contains(id) {
                            Text("Always blocked").font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
                        } else {
                            Button { model.blockedApps.removeAll { $0 == id } } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Unblock \(id)")
                        }
                    }
                }
                HStack {
                    Button("Forget last 5 minutes") { model.onForgetLast5Minutes?() }
                    Button("Export JSON") { model.onExportData?() }
                }
            }
        case .memory:
            VStack(alignment: .leading, spacing: 12) {
                Text("Memory & Local SQLite").font(RotType.displayTitle)
                Text("Stored under ~/Library/Application Support/Rot/ (owner-only 0700). Screen-off turns are strictly isolated.")
                    .font(RotType.cardBody).foregroundStyle(RotColors.inkSecondary)
                HStack {
                    Button("Forget last 5 minutes") { model.onForgetLast5Minutes?() }
                    Button("Export all memory") { model.onExportData?() }
                }
            }
        case .skillsMCP:
            VStack(alignment: .leading, spacing: 12) {
                Text("Skills & MCP Servers").font(RotType.displayTitle)
                Text("Start a question with a skill's name to use it.")
                    .font(RotType.cardBody).foregroundStyle(RotColors.inkSecondary)
                ForEach(model.installedSkills, id: \.id) { skill in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "/\(skill.id)").font(.system(.body, design: .monospaced))
                        Text(verbatim: skill.description)
                            .font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
                    }
                }
                Text("MCP servers can't be added from Settings yet.")
                    .font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
            }
        case .diagnostics:
            VStack(alignment: .leading, spacing: 12) {
                Text("Diagnostics & Permissions").font(RotType.displayTitle)
                if let build = Bundle.main.object(forInfoDictionaryKey: "RotBuild") as? String {
                    Text("Build \(build)").font(RotType.chip).textSelection(.enabled)
                }
                ForEach(RotPermission.allCases) { PermissionRow(permission: $0) }
                Text("Signing: \(model.signingHealth)").font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
                Button("Export redacted diagnostics") {
                    if let data = try? DiagnosticLogger.exportRedactedJSON() {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "rot-diagnostics.json"
                        if panel.runModal() == .OK, let url = panel.url {
                            try? data.write(to: url, options: .atomic)
                        }
                    }
                }
            }
        }
    }

    private func keyRow(title: String, account: String) -> some View {
        let configured = model.configuredKeys.contains(account)
        return HStack(spacing: 8) {
            VStack(alignment: .leading) {
                Text(verbatim: title).font(RotType.cardHeading)
                Text(configured ? "Configured in Keychain" : "Not configured")
                    .font(RotType.chip)
                    .foregroundStyle(configured ? RotColors.statusLocal : RotColors.inkSecondary)
            }
            Spacer()
            SecureField("Paste key…", text: Binding(
                get: { keyDrafts[account] ?? "" },
                set: { keyDrafts[account] = $0 }
            ))
            .accessibilityLabel("\(title) key")
            .frame(width: 200)
            Button("Save") {
                let value = keyDrafts[account] ?? ""
                keyDrafts[account] = ""
                Task { await model.saveKey(account: account, secret: value) }
            }
            .disabled((keyDrafts[account] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel("Save \(title) key")
            if configured {
                Button("Remove") { Task { await model.deleteKey(account: account) } }
                    .accessibilityLabel("Remove \(title) key")
            }
        }
        .disabled(model.pendingKeys.contains(account))
    }
}

public struct SkillSummary: Equatable, Sendable {
    public let id: String
    public let description: String

    public init(id: String, description: String) {
        self.id = id
        self.description = description
    }
}

/// The macOS permissions Rot can use. Requests only ever follow a click on the row's button.
@MainActor
public enum RotPermission: String, CaseIterable, Identifiable {
    case screenRecording, accessibility, inputMonitoring, microphone

    public nonisolated var id: String { rawValue }

    var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        case .inputMonitoring: "Input Monitoring"
        case .microphone: "Microphone"
        }
    }

    var purpose: String {
        switch self {
        case .screenRecording: "Answer questions about what's on your screen"
        case .accessibility: "Find buttons precisely and dictate"
        case .inputMonitoring: "Push-to-talk from any app"
        case .microphone: "Talk and dictate"
        }
    }

    private var settingsPane: String {
        switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .microphone: "Privacy_Microphone"
        }
    }

    public var isGranted: Bool {
        switch self {
        case .screenRecording: CGPreflightScreenCaptureAccess()
        case .accessibility: AXIsProcessTrusted()
        case .inputMonitoring: CGPreflightListenEventAccess()
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }
    }

    /// Shows the system prompt the first time. After a refusal only System Settings can change it.
    func request() async {
        let granted: Bool
        switch self {
        case .screenRecording: granted = CGRequestScreenCaptureAccess()
        case .accessibility:
            granted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            return // The system prompt has its own button to System Settings.
        case .inputMonitoring: granted = CGRequestListenEventAccess()
        case .microphone: granted = await AVCaptureDevice.requestAccess(for: .audio)
        }
        if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(settingsPane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct PermissionRow: View {
    let permission: RotPermission
    @State private var granted = false

    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(granted ? RotColors.statusLocal : RotColors.inkSecondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(permission.title).font(RotType.cardHeading)
                Text(permission.purpose).font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
            }
            Spacer()
            if granted {
                Text("On").font(RotType.chip).foregroundStyle(RotColors.statusLocal)
            } else {
                Button("Turn On") {
                    Task {
                        await permission.request()
                        granted = permission.isGranted
                    }
                }
                .accessibilityLabel("Turn on \(permission.title)")
            }
        }
        .padding(10)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .task {
            // macOS sends no notification when a grant changes, so check while the row is visible.
            while !Task.isCancelled {
                granted = permission.isGranted
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }
}

/// 4-step Onboarding flow: Permissions & Signing -> Voice -> Brain -> Hotkey Coexistence & Privacy.
public struct OnboardingView: View {
    @ObservedObject public var model: SettingsViewModel
    public let onFinish: () -> Void
    @State private var step = 0

    public init(model: SettingsViewModel, step: Int = 0, onFinish: @escaping () -> Void) {
        self.model = model
        self.onFinish = onFinish
        _step = State(initialValue: step)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 6) {
                ForEach(0..<4, id: \.self) { i in
                    Capsule()
                        .fill(i <= step ? RotColors.accentPrimary : Color.primary.opacity(0.16))
                        .frame(width: i == step ? 34 : 18, height: 5)
                }
                Spacer()
                Text("Step \(step + 1) of 4").font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
            }

            switch step {
            case 0:
                Text("Permissions").font(RotType.displayTitle)
                Text("Turn on only what you want to use. You can change these later in Settings.")
                    .font(RotType.cardBody).foregroundStyle(RotColors.inkSecondary)
                ForEach(RotPermission.allCases) { PermissionRow(permission: $0) }
            case 1:
                Text("Voice Engine (0 MB Default)").font(RotType.displayTitle)
                Text("Rot listens and speaks with the engines built into macOS, so there is nothing to download. For a more natural voice, add an Enhanced voice in System Settings → Accessibility → Spoken Content.")
                    .font(RotType.cardBody).foregroundStyle(RotColors.inkSecondary)
            case 2:
                Text("Choose Who You Talk To").font(RotType.displayTitle)
                BrainPicker(model: model)
                Picker("What may be sent", selection: $model.privacyMode) {
                    Text("Talk live: your words and a picture of your screen go to \(model.liveBrain.company) each time").tag(PrivacyMode.cloudFast)
                    Text("Ask me every time").tag(PrivacyMode.perTurnConfirm)
                    Text("Nothing. Keep everything on this Mac").tag(PrivacyMode.localOnly)
                }
                .pickerStyle(.radioGroup)
                .font(RotType.cardBody)
            default:
                Text("Hotkeys & Privacy").font(RotType.displayTitle)
                Picker("Push-to-talk hotkey", selection: $model.hotkeyPreset) {
                    ForEach(HotkeyPreset.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Text("Rot never silently overrides your shortcuts and pauses automatically in sensitive apps like 1Password or Keychain.")
                    .font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
            }

            Spacer()

            HStack {
                if step > 0 {
                    Button("Back") { step -= 1 }
                }
                Spacer()
                Button(step < 3 ? "Continue" : "Start Using Rot") {
                    if step < 3 { step += 1 } else { onFinish() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(28)
        .frame(width: 620, height: 600)
    }
}
