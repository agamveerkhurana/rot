import AppKit
import RotCore
import SwiftUI
import UniformTypeIdentifiers

/// Top-level 8-state shell for Dynamic Notch Mode and Floating Compact Bar Mode.
public struct NotchShellView: View {
    @ObservedObject public var model: NotchViewModel
    public let useDynamicNotch: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted = false

    public init(model: NotchViewModel, useDynamicNotch: Bool) {
        self.model = model
        self.useDynamicNotch = useDynamicNotch
    }

    public var body: some View {
        let content = shellBody
            .animation(RotMotion.morph(reduceMotion: reduceMotion), value: model.mode)
            .animation(RotMotion.snap(reduceMotion: reduceMotion), value: model.isExpandedForTyping)
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers)
            }
            .popover(isPresented: $model.quickActionsOpen, arrowEdge: .bottom) {
                QuickActionsPopover(model: model)
            }
            .popover(isPresented: $model.showWhatRotSees, arrowEdge: .bottom) {
                WhatRotSeesPopover(model: model)
            }

        shellContainer(content)
            .preferredColorScheme(useDynamicNotch ? .dark : model.appearance.colorScheme)
    }

    @ViewBuilder
    private func shellContainer<C: View>(_ content: C) -> some View {
        if useDynamicNotch {
            content
                .padding(.top, model.mode == .collapsed && !model.isExpandedForTyping ? 0 : 28)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Color.black)
                .clipShape(DynamicNotchShape(shoulderRadius: 10, bottomRadius: 20))
                .overlay(
                    DynamicNotchShape(shoulderRadius: 10, bottomRadius: 20)
                        .stroke(.white.opacity(isDropTargeted ? 0.55 : 0.14), lineWidth: isDropTargeted ? 1.5 : 0.75)
                )
        } else {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .rotSurface(model.mode == .drawer ? .drawer : .card, cornerRadius: model.mode == .collapsed ? 24 : 20, elevation: 18)
                .overlay(
                    RoundedRectangle(cornerRadius: model.mode == .collapsed ? 24 : 20, style: .continuous)
                        .strokeBorder(RotColors.accentPrimary.opacity(isDropTargeted ? 0.75 : 0), lineWidth: 1.5)
                )
        }
    }

    @ViewBuilder
    private var shellBody: some View {
        switch model.mode {
        case .collapsed:
            if model.isExpandedForTyping {
                CompactInputView(model: model)
            } else {
                CollapsedNotchChrome(model: model)
            }
        case .listening:
            ListeningWaveformView(model: model)
        case .thinking:
            ThinkingBarView(model: model)
        case .streaming:
            StreamingResponseView(model: model)
        case .consent:
            ConsentChipView(model: model)
        case .drive:
            DriveInlineBarView(model: model)
        case .error:
            ErrorRecoveryView(model: model)
        case .drawer:
            if let text = model.dictationReview {
                VStack(alignment: .leading, spacing: 14) {
                    Label("Review dictation", systemImage: "lock").font(.headline)
                    Text("Rot couldn’t confirm insertion in the original field. Check the field before pasting.")
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(verbatim: text).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack {
                        Button("Discard") { model.collapse() }
                        Spacer()
                        Button("Copy to Clipboard") { model.copyDictation() }.buttonStyle(.borderedProminent)
                    }
                }
                .padding(20)
            } else {
                DrawerView(model: model)
            }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let direct = item as? URL {
                url = direct
            } else {
                url = nil
            }
            if let url {
                Task { @MainActor in
                    model.onAttachFile?(url)
                }
            }
        }
        return true
    }
}

private struct CollapsedNotchChrome: View {
    @ObservedObject var model: NotchViewModel

    var body: some View {
        HStack(spacing: 0) {
            PrivacyStatusDot(mode: model.privacyMode, screenContext: model.screenContext)
                .padding(.leading, 14)
            Spacer(minLength: 80)
            Button {
                model.transition(to: .collapsed, focusInput: true)
            } label: {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(RotColors.irisCyan)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Ask Rot")
            .padding(.trailing, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            model.transition(to: .collapsed, focusInput: true)
        }
    }
}

public struct PrivacyStatusDot: View {
    public let mode: PrivacyMode
    public let screenContext: ScreenContextMode

    public init(mode: PrivacyMode, screenContext: ScreenContextMode) {
        self.mode = mode
        self.screenContext = screenContext
    }

    private var color: Color {
        switch mode {
        case .localOnly: RotColors.statusLocal
        case .perTurnConfirm: RotColors.statusConfirm
        case .cloudFast: screenContext == .off ? RotColors.inkSecondary : RotColors.statusCloud
        }
    }

    public var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
            .accessibilityLabel("Privacy mode: \(mode.rawValue)")
    }
}

private struct AttachmentList: View {
    @ObservedObject var model: NotchViewModel

    var body: some View {
        if !model.selectedFiles.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("For this question (\(model.selectedFiles.count))").font(.headline)
                ForEach(model.selectedFiles) { file in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: file.name).lineLimit(2).truncationMode(.middle)
                            Text("Revision \(file.revision)").font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove") { model.onRemoveFile?(file.id) }
                            .accessibilityLabel("Remove \(file.name)")
                    }
                }
                Text("Removing a file leaves its local index in place.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct CompactInputView: View {
    @ObservedObject var model: NotchViewModel
    @FocusState private var editing: Bool

    private var isEmpty: Bool {
        model.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    model.showWhatRotSees.toggle()
                } label: {
                    HStack(spacing: 5) {
                        PrivacyStatusDot(mode: model.privacyMode, screenContext: model.screenContext)
                        Image(systemName: screenSymbol)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(screenColor)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Screen & privacy — click to see what Rot sees")
                .accessibilityLabel("Privacy and screen context")

                TextField("Ask anything about this screen…", text: $model.draftText)
                    .font(RotType.barInput)
                    .textFieldStyle(.plain)
                    .focused($editing)
                    .onSubmit { model.submitDraft() }
                    .onAppear {
                        Task { @MainActor in editing = true }
                    }
                    .onChange(of: model.focusTick) { _, _ in
                        Task { @MainActor in editing = true }
                    }
                    .onChange(of: editing) { _, focused in
                        model.isTypingFocused = focused
                    }

                Button {
                    model.quickActionsOpen.toggle()
                } label: {
                    KeycapBadge("⌘K")
                }
                .buttonStyle(.plain)
                .help("Actions (⌘K)")
                .accessibilityLabel("Open quick actions")

                Button {
                    model.toggleDrawer()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(RotColors.inkSecondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help("Expand drawer")
                .accessibilityLabel("Expand drawer")

                Button {
                    if isEmpty {
                        model.transition(to: .listening)
                        model.onStartVoice?()
                    } else {
                        model.submitDraft()
                    }
                } label: {
                    Image(systemName: isEmpty ? "mic.fill" : "arrow.up")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(RotColors.irisGradient, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isEmpty ? "Talk" : "Send")
            }
            .padding(.horizontal, 12)
            .frame(height: 48)

            if !model.whatRotSees.isEmpty {
                ContextMiniStrip(summary: model.whatRotSees) {
                    model.showWhatRotSees = true
                }
            }
        }
    }

    private var screenSymbol: String {
        switch model.screenContext {
        case .current: "display"
        case .cached: "clock.arrow.circlepath"
        case .off: "eye.slash"
        }
    }

    private var screenColor: Color {
        switch model.screenContext {
        case .current: RotColors.accentPrimary
        case .cached: RotColors.statusConfirm
        case .off: RotColors.inkSecondary
        }
    }
}

private struct ContextMiniStrip: View {
    let summary: WhatRotSeesSummary
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if summary.redactedSensitiveApp {
                Label("Screen paused for privacy", systemImage: "lock.shield")
                    .foregroundStyle(RotColors.statusConfirm)
            } else if let app = summary.activeAppName {
                Label(app, systemImage: "macwindow")
                    .foregroundStyle(RotColors.inkSecondary)
            }
            if let file = summary.attachedFiles.first {
                Label("\(summary.attachedFiles.count) · \(file)", systemImage: "paperclip")
                    .foregroundStyle(RotColors.inkSecondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .font(RotType.chip)
        .padding(.horizontal, 14)
        .padding(.bottom, 7)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}

public struct ListeningWaveformView: View {
    @ObservedObject var model: NotchViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: NotchViewModel) {
        self.model = model
    }

    public var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(RotColors.statusListening)
                .frame(width: 8, height: 8)

            TimelineView(.animation(paused: reduceMotion || model.mode != .listening)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                Canvas { ctx, size in
                    let bars = 12
                    let gap: CGFloat = 3
                    let barW = (size.width - CGFloat(bars - 1) * gap) / CGFloat(bars)
                    let energy = max(0.18, min(1.0, model.rmsLevel * 1.6))
                    for i in 0..<bars {
                        let phase = Double(i) * 0.55 + t * 8.0
                        let wave = reduceMotion ? 0.5 : (0.35 + 0.65 * abs(sin(phase)))
                        let h = max(4, size.height * CGFloat(wave * energy))
                        let rect = CGRect(x: CGFloat(i) * (barW + gap), y: (size.height - h) / 2, width: barW, height: h)
                        ctx.fill(Path(roundedRect: rect, cornerRadius: barW / 2), with: .color(RotColors.irisCyan))
                    }
                }
            }
            .frame(width: 66, height: 22)
            .accessibilityHidden(true)

            Text(verbatim: model.partialTranscript.isEmpty ? "Listening…" : model.partialTranscript)
                .font(RotType.barInput)
                .foregroundStyle(model.partialTranscript.isEmpty ? RotColors.inkSecondary : RotColors.inkPrimary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                model.handleEscape()
            } label: {
                KeycapBadge("Esc")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel recording")

            Button {
                model.onStopVoice?()
                model.transition(to: .thinking)
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(RotColors.statusListening, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Finish recording")
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
    }
}

struct ThinkingBarView: View {
    @ObservedObject var model: NotchViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            TimelineView(.animation(paused: reduceMotion || model.mode != .thinking)) { context in
                let angle = reduceMotion ? 0 : (context.date.timeIntervalSinceReferenceDate * 220).truncatingRemainder(dividingBy: 360)
                Circle()
                    .trim(from: 0.12, to: 0.85)
                    .stroke(RotColors.irisGradient, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .frame(width: 16, height: 16)
                    .rotationEffect(.degrees(angle))
            }

            Text(verbatim: model.thinkingPhase)
                .font(RotType.barInput)
                .foregroundStyle(RotColors.inkPrimary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                model.stopRequest()
            } label: {
                HStack(spacing: 4) {
                    Text("Stop")
                        .font(RotType.chip)
                    KeycapBadge("Esc")
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop request")
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
    }
}

private struct CitationLinks: View {
    let citations: [Citation]
    var body: some View {
        if !citations.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(citations) { cite in
                        Button {
                            if let url = URL(string: cite.url),
                               url.scheme == "https" || url.scheme == "http" {
                                NSWorkspace.shared.open(url)
                            }
                        } label: {
                            Label(cite.title, systemImage: "link")
                                .font(RotType.chip)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.primary.opacity(0.07), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

struct StreamingResponseView: View {
    @ObservedObject var model: NotchViewModel
    @State private var copied = false

    private var renderedMarkdown: AttributedString {
        (try? AttributedString(markdown: model.streamingText, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(model.streamingText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(RotColors.irisCyan)
                Text(verbatim: model.privacyLabel)
                    .font(RotType.chip)
                    .foregroundStyle(RotColors.inkSecondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.streamingText, forType: .string)
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .help("Copy response")

                Button {
                    model.transition(to: .drawer, focusInput: true)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .help("Expand drawer")

                Button {
                    if model.isTurnActive { model.stopRequest() } else { model.handleEscape() }
                } label: {
                    Image(systemName: model.isTurnActive ? "stop.fill" : "xmark")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.plain)
                .help(model.isTurnActive ? "Stop request (Esc)" : "Dismiss (Esc)")
                .accessibilityLabel(model.isTurnActive ? "Stop request" : "Dismiss response")
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(renderedMarkdown)
                        .font(RotType.cardBody)
                        .foregroundStyle(RotColors.inkPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let details = model.replyDetails {
                        Text(verbatim: details).font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
                    }
                    CitationLinks(citations: model.citations)
                }
            }

            if !model.followUps.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(model.followUps) { chip in
                            Button {
                                model.draftText = chip.prompt
                                model.submitDraft()
                            } label: {
                                Text(verbatim: chip.label)
                                    .font(RotType.chip)
                                    .foregroundStyle(RotColors.inkPrimary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(.primary.opacity(0.08), in: Capsule())
                                    .overlay(Capsule().strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// A card owns its native buttons and their immutable callbacks for the lifetime of its request ID.
private struct ConsentButton: NSViewRepresentable {
    let title: String
    var key = ""
    let help: String
    let action: @MainActor () -> Void

    @MainActor final class Handler: NSObject {
        let run: @MainActor () -> Void
        init(_ run: @escaping @MainActor () -> Void) { self.run = run }
        @objc func press() { run() }
    }

    func makeCoordinator() -> Handler { Handler(action) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: title, target: context.coordinator, action: #selector(Handler.press))
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.keyEquivalent = key
        button.setAccessibilityLabel(title)
        button.setAccessibilityHelp(help)
        button.toolTip = help
        button.setAccessibilityRole(.button)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {
        button.keyEquivalent = key
        button.keyEquivalentModifierMask = []
    }
}

/// Inline plain-language consent chip replacing blocking `NSAlert.runModal()`.
struct ConsentChipView: View {
    @ObservedObject var model: NotchViewModel

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(verbatim: label)
                .font(RotType.cardBody.weight(.semibold))
                .foregroundStyle(RotColors.inkSecondary)
                .fixedSize()
            Text(verbatim: value)
                .font(RotType.cardBody)
                .foregroundStyle(RotColors.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        if let req = model.activeConsent {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: req.riskTier >= .t2Sensitive ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(req.riskTier >= .t2Sensitive ? RotColors.statusError : RotColors.statusConfirm)
                        .accessibilityHidden(true)
                    Text("Approve sharing?")
                        .font(RotType.cardHeading)
                        .foregroundStyle(RotColors.inkPrimary)
                    Spacer()
                    if req.includesScreen {
                        Label("Screen", systemImage: "display")
                            .font(RotType.chip)
                            .foregroundStyle(RotColors.inkPrimary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(RotColors.statusConfirm.opacity(0.16), in: Capsule())
                    }
                }

                ScrollView {
                    Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 6) {
                        row("To", req.destination)
                        if let details = req.sharingDetails {
                            row("Action", details.operation)
                            row("Screen", details.screen)
                            row("Files", details.files.isEmpty ? "None" : details.files.joined(separator: "\n"))
                            row("Memory", details.memory.isEmpty ? "None" : details.memory.joined(separator: ", "))
                            if !details.context.isEmpty { row("Context", details.context.joined(separator: ", ")) }
                        } else {
                            row("Action", req.payloadSummary)
                            row("Screen", req.includesScreen ? "Included" : "Off")
                        }
                        row("Duration", req.allowsSessionApproval ? "Once or until this session ends for matching requests" : "This request only")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if req.sharingDetails?.files.isEmpty == false { AttachmentList(model: model) }
                }
                .id(req.id)

                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    ConsentButton(title: "Cancel", key: "\u{1b}", help: "Decline sharing") {
                        model.resolveConsent(.deny, id: req.id)
                    }
                    if req.hasDisclosure && req.allowsSessionApproval {
                        ConsentButton(title: "Allow session", help: "Allow matching requests for this session") {
                            model.resolveConsent(.allowForSession, id: req.id)
                        }
                    }
                    if req.hasDisclosure {
                        ConsentButton(title: "Allow once", help: "Send this request to \(req.destination)") {
                            model.resolveConsent(.allowOnce, id: req.id)
                        }
                    }
                }
                .id(req.id)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(RotColors.statusConfirm.opacity(0.45), lineWidth: 1)
            )
        }
    }
}

struct DriveInlineBarView: View {
    @ObservedObject var model: NotchViewModel

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(RotColors.statusDrive)
                .frame(width: 8, height: 8)
            Text(verbatim: model.driveHUD.currentActionLabel.isEmpty ? "Drive active" : model.driveHUD.currentActionLabel)
                .font(RotType.badgeLabel)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(model.driveHUD.isPaused ? "Resume" : "Pause") {
                model.onDrivePauseToggle?()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button("Stop") {
                model.handleEscape()
            }
            .buttonStyle(.borderedProminent)
            .tint(RotColors.statusDrive)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
    }
}

struct ErrorRecoveryView: View {
    @ObservedObject var model: NotchViewModel

    var body: some View {
        if let err = model.activeError {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(RotColors.statusError)
                    Text(verbatim: err.userMessage)
                        .font(RotType.cardHeading)
                        .foregroundStyle(RotColors.inkPrimary)
                        .lineLimit(2)
                    Spacer()
                }
                if let action = err.suggestedAction, !action.isEmpty {
                    Text(verbatim: action)
                        .font(RotType.chip)
                        .foregroundStyle(RotColors.inkSecondary)
                        .lineLimit(2)
                }
                HStack {
                    Spacer()
                    if err.code == .permissionDenied || err.code == .noProviderConfigured {
                        Button("Open Settings") {
                            model.collapse()
                            model.onOpenSettings?()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button("Dismiss") { model.handleEscape() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

/// Deliberate-only expanded drawer (NEVER auto-opened on reports or errors!).
struct DrawerView: View {
    @ObservedObject var model: NotchViewModel
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                PrivacyStatusDot(mode: model.privacyMode, screenContext: model.screenContext)
                Text(verbatim: model.privacyLabel)
                    .font(RotType.chip)
                    .foregroundStyle(RotColors.inkSecondary)
                Picker("Tab", selection: $model.selectedDrawerTab) {
                    Text("Chat").tag("chat")
                    Text("Context").tag("context")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                Spacer()
                Button { model.quickActionsOpen.toggle() } label: { KeycapBadge("⌘K") }
                    .buttonStyle(.plain)
                Button { model.onOpenSettings?() } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.plain)
                .help("Settings (⌘,)")
                Button { model.toggleDrawer() } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                }
                .buttonStyle(.plain)
                .help(model.isTurnActive ? "Show active request" : "Collapse to pill")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().opacity(0.4)

            Group {
                switch model.selectedDrawerTab {
                case "context":
                    DrawerContextTab(model: model)
                default:
                    DrawerChatTab(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.4)

            HStack(spacing: 8) {
                if model.isTurnActive {
                    Button("Stop", systemImage: "stop.fill") { model.stopRequest() }
                        .accessibilityLabel("Stop request")
                }
                TextField("Follow up…", text: $model.draftText)
                    .font(RotType.barInput)
                    .textFieldStyle(.plain)
                    .focused($editing)
                    .onSubmit { model.submitDraft() }
                Button {
                    model.transition(to: .listening)
                    model.onStartVoice?()
                } label: {
                    Image(systemName: "mic.fill")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                Button {
                    model.submitDraft()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(RotColors.irisGradient, in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
}

private struct DrawerChatTab: View {
    @ObservedObject var model: NotchViewModel

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if model.messages.isEmpty {
                    ContentUnavailableView(
                        "Ask about your screen",
                        systemImage: "sparkles",
                        description: Text("Type below, hold your voice hotkey, or drop a file onto the pill.")
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                }
                ForEach(model.messages) { msg in
                    HStack {
                        if msg.role == .user { Spacer(minLength: 80) }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: msg.text)
                                .font(RotType.cardBody)
                                .foregroundStyle(msg.role == .user ? .white : RotColors.inkPrimary)
                                .textSelection(.enabled)
                            CitationLinks(citations: msg.citations)
                            if let details = msg.replyDetails {
                                Text(verbatim: details).font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            msg.role == .user ? AnyShapeStyle(RotColors.accentPrimary) : AnyShapeStyle(.primary.opacity(0.07)),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                        if msg.role != .user { Spacer(minLength: 60) }
                    }
                }
            }
            .padding(14)
        }
    }
}

private struct DrawerContextTab: View {
    @ObservedObject var model: NotchViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("What Rot Sees").font(RotType.cardHeading)
                if model.whatRotSees.redactedSensitiveApp {
                    Label("Screen capture paused for privacy", systemImage: "lock.shield")
                        .foregroundStyle(RotColors.statusConfirm)
                }
                if let app = model.whatRotSees.activeAppName {
                    Label("App: \(app)", systemImage: "macwindow")
                }
                if let title = model.whatRotSees.windowTitle {
                    Label("Window: \(title)", systemImage: "rectangle.topthird.inset.filled")
                        .lineLimit(2)
                }
                if let url = model.whatRotSees.browserURL {
                    Label(url, systemImage: "globe")
                        .lineLimit(1)
                }
                if let sel = model.whatRotSees.selectedTextPreview, !sel.isEmpty {
                    Text("Selected text").font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
                    Text(verbatim: sel)
                        .font(RotType.cardBody)
                        .padding(10)
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                }
                AttachmentList(model: model)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}


struct QuickActionsPopover: View {
    @ObservedObject var model: NotchViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Quick Actions").font(RotType.chip).foregroundStyle(RotColors.inkSecondary).padding(.bottom, 4)
            Picker("Screen", selection: $model.screenContext) {
                Text("Current").tag(ScreenContextMode.current)
                Text("Cached").tag(ScreenContextMode.cached)
                Text("Off").tag(ScreenContextMode.off)
            }
            .pickerStyle(.segmented)
            .padding(.bottom, 4)

            Toggle("Request capture exclusion for the notch", isOn: Binding(
                get: { model.stealthMode },
                set: {
                    model.stealthMode = $0
                    model.onToggleStealth?($0)
                }
            ))
            .font(RotType.chip)
            .padding(.vertical, 2)

            Divider()
            actionButton("Dictate", systemImage: "mic") {
                model.quickActionsOpen = false
                model.transition(to: .listening)
                model.onStartDictation?()
            }
            actionButton("Clear overlay", systemImage: "sparkles.rectangle.stack") {
                model.quickActionsOpen = false
                model.onClearOverlay?()
            }
            actionButton("Settings…", systemImage: "gearshape") {
                model.quickActionsOpen = false
                model.onOpenSettings?()
            }
            actionButton("Quit Rot", systemImage: "power") {
                NSApp.terminate(nil)
            }
        }
        .padding(12)
        .frame(width: 260)
    }

    private func actionButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(RotType.cardBody)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }
}

struct WhatRotSeesPopover: View {
    @ObservedObject var model: NotchViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                PrivacyStatusDot(mode: model.privacyMode, screenContext: model.screenContext)
                Text(verbatim: "What Rot Sees").font(RotType.cardHeading)
                Spacer()
                Text(verbatim: model.privacyLabel).font(RotType.chip).foregroundStyle(RotColors.inkSecondary)
            }
            Divider()
            if model.whatRotSees.redactedSensitiveApp {
                Label("Screen paused for privacy", systemImage: "lock.shield")
                    .font(RotType.chip)
                    .foregroundStyle(RotColors.statusConfirm)
            }
            if let app = model.whatRotSees.activeAppName {
                Label(app, systemImage: "macwindow").font(RotType.chip)
            }
            if let title = model.whatRotSees.windowTitle {
                Label(title, systemImage: "rectangle").font(RotType.chip).lineLimit(2)
            }
            if let url = model.whatRotSees.browserURL {
                Label(url, systemImage: "globe").font(RotType.chip).lineLimit(1)
            }
            if !model.selectedFiles.isEmpty {
                ScrollView { AttachmentList(model: model) }.frame(maxHeight: 210)
            }
            Text("Screen mode: \(model.screenContext.rawValue.capitalized)")
                .font(RotType.chip)
                .foregroundStyle(RotColors.inkSecondary)
        }
        .padding(12)
        .frame(width: 280)
    }
}
