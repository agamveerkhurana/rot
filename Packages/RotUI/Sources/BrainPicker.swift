import AppKit
import RotBrain
import RotCore
import SwiftUI

public extension LiveBrain {
    var title: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .gemini: "Gemini Live"
        }
    }

    /// Who receives what the user says and shows.
    var company: String {
        switch self {
        case .claude: "Anthropic"
        case .codex: "OpenAI"
        case .gemini: "Google"
        }
    }

    var summary: String {
        switch self {
        case .claude: "What Rot is built and tuned for. Quick replies, and it signs in with your own Claude account."
        case .codex: "Signs in with your own ChatGPT account. Takes a few seconds longer to start each reply."
        case .gemini: "Answers in Gemini's own live voice. Needs a Google API key and no other app."
        }
    }

    /// Its name in the list of command lines found on this Mac.
    var connection: String? {
        switch self {
        case .claude: "Claude CLI"
        case .codex: "Codex CLI"
        case .gemini: nil
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .claude: "sparkles"
        case .codex: "terminal"
        case .gemini: "waveform"
        }
    }

    fileprivate var help: URL {
        switch self {
        case .claude: URL(string: "https://code.claude.com")!
        case .codex: URL(string: "https://developers.openai.com/codex/cli")!
        case .gemini: URL(string: "https://aistudio.google.com/apikey")!
        }
    }

    /// The company's own sign-in, run by its own program. Rot never sees the password or the login.
    fileprivate var signIn: String? {
        switch self {
        case .claude: "claude auth login"
        case .codex: "codex login"
        case .gemini: nil
        }
    }
}

/// The three models a live session can use, and what each still needs.
struct BrainPicker: View {
    @ObservedObject var model: SettingsViewModel
    @State private var key = ""

    var body: some View {
        VStack(spacing: 8) {
            ForEach(LiveBrain.allCases) { row($0) }
        }
    }

    private func isReady(_ brain: LiveBrain) -> Bool {
        brain.connection.map(model.availableConnections.contains) ?? model.hasKey(for: .gemini)
    }

    private func row(_ brain: LiveBrain) -> some View {
        let chosen = model.liveBrain == brain
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                model.liveBrain = brain
                if brain != .gemini { model.cliBridgeEnabled = true }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: brain.symbol).font(.system(size: 17, weight: .medium)).frame(width: 24)
                        .foregroundStyle(chosen ? RotColors.accentPrimary : RotColors.inkSecondary)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(brain.title).font(RotType.cardHeading)
                            if brain == .claude {
                                Text("Recommended").font(RotType.chip).foregroundStyle(RotColors.accentPrimary)
                            }
                        }
                        Text(brain.summary).font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: chosen ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(chosen ? RotColors.accentPrimary : RotColors.inkSecondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            if chosen { needs(brain).padding(.leading, 36) }
        }
        .padding(12)
        .background(.primary.opacity(chosen ? 0.07 : 0.03), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(chosen ? RotColors.accentPrimary.opacity(0.7) : .clear, lineWidth: 1.5))
    }

    @ViewBuilder
    private func needs(_ brain: LiveBrain) -> some View {
        HStack(spacing: 10) {
            if let command = brain.signIn {
                if isReady(brain) {
                    Label("Found on this Mac", systemImage: "checkmark.circle.fill").foregroundStyle(RotColors.statusLocal)
                    Button("Sign In…") { Self.run(command) }.help("Opens Terminal and runs \(command)")
                } else {
                    Text("Not on this Mac yet.").foregroundStyle(RotColors.inkSecondary)
                    Link("Install \(brain.title)", destination: brain.help)
                    Text("then reopen Rot.").foregroundStyle(RotColors.inkSecondary)
                }
            } else if isReady(brain) {
                Label("Key saved in your Keychain", systemImage: "checkmark.circle.fill").foregroundStyle(RotColors.statusLocal)
            } else {
                SecureField("Paste your Google API key", text: $key).textFieldStyle(.roundedBorder).frame(maxWidth: 240)
                Button("Save") {
                    let secret = key
                    key = ""
                    Task { await model.saveKey(account: ProviderDefaults.secretAccount(for: .gemini)!, secret: secret) }
                }
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Link("Get a key", destination: brain.help)
            }
            Spacer(minLength: 0)
        }
        .font(RotType.chip)
    }

    /// Terminal opens a .command file by itself, so this needs no permission to control it.
    private static func run(_ command: String) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Rot sign in.command")
        // The same places Rot looks for these programs.
        let script = "#!/bin/zsh\nexport PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"\n\(command)\n"
        do {
            try Data(script.utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            NSWorkspace.shared.open(file)
        } catch { NSSound.beep() }
    }
}
