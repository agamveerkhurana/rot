import AppKit
import RotCore
import Combine
import SwiftUI

/// Non-activating borderless panel that catches Escape reliably even when TextField is disabled.
public final class NotchPanel: NSPanel {
    public var allowsKeyFocus: Bool = true
    public var onEscape: (() -> Void)?
    var consentPresented = false
    var onQuickActions: (() -> Void)?
    var onSettings: (() -> Void)?

    private func blocksSubmit(_ event: NSEvent) -> Bool {
        consentPresented && (event.keyCode == 36 || event.keyCode == 76)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if blocksSubmit(event) { return true }
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "k":
                if !consentPresented && !event.isARepeat { onQuickActions?() }
                return true
            case ",":
                if !consentPresented && !event.isARepeat { onSettings?() }
                return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = RotWindowLevel.notchPanel.nsLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false // Rendered cleanly by RotSurface continuous-corner shadow.
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = RotWindowLevel.standardCollectionBehavior
        sharingType = .none
    }

    public override var canBecomeKey: Bool { allowsKeyFocus }
    public override var canBecomeMain: Bool { false }

    public override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    public override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, blocksSubmit(event) { return }
        if event.type == .keyDown, event.keyCode == 53 {
            onEscape?()
            return
        }
        super.sendEvent(event)
    }
}

/// Manages the tightly framed top-center `NotchPanel`, focus retention, and `InputIntercepting` sync.
/// Zero duplicate `CGEventTap` — defers global Escape solely to `RotCore.InputIntercepting` (C3).
@MainActor
public final class NotchPanelController: NSObject {
    public let viewModel: NotchViewModel
    public let panel: NotchPanel
    public var onExclusionRectChanged: ((CGRect?) -> Void)?

    private let inputInterceptor: (any InputIntercepting)?
    private var escapeRegistrationID: UUID?
    private var subscriptions = Set<AnyCancellable>()
    private var hostingView: NSHostingView<NotchShellView>?
    private var lastDynamicNotch = false
    private var lastTargetScreenID: CGDirectDisplayID?

    public init(
        viewModel: NotchViewModel = NotchViewModel(),
        inputInterceptor: (any InputIntercepting)? = nil
    ) {
        self.viewModel = viewModel
        self.inputInterceptor = inputInterceptor
        self.panel = NotchPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 48))
        super.init()

        panel.onQuickActions = { [weak self] in
            guard let model = self?.viewModel, model.activeConsent == nil else { return }
            model.quickActionsOpen.toggle()
        }
        panel.onSettings = { [weak self] in self?.viewModel.onOpenSettings?() }
        panel.onEscape = { [weak self] in
            self?.handleEscape()
        }
        viewModel.onFrameChangeRequested = { [weak self] in
            self?.applyGeometry(animated: true)
        }
        viewModel.onToggleStealth = { [weak self] stealth in
            self?.panel.sharingType = stealth ? .none : .readOnly
        }

        // Default to `.none` sharing hint so overlays/bar stay hidden from legacy screen capture.
        panel.sharingType = .none
        mountContentView(useDynamicNotch: false)

        // Safe `didResignKey`: never dismiss during listening, thinking, consent, streaming, drive, or drawer!
        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: panel)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.viewModel.shouldAllowResignKeyDismiss && self.panel.isVisible {
                    self.hide()
                }
            }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applyGeometry(animated: false)
            }
            .store(in: &subscriptions)

        viewModel.$mode
            .combineLatest(viewModel.$isTypingFocused, viewModel.$isTurnActive)
            .sink { [weak self] mode, typing, active in
                self?.syncModalState(mode: mode, typing: typing, turnActive: active)
            }
            .store(in: &subscriptions)

        viewModel.$displayStyle.removeDuplicates().dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyGeometry(animated: false) }
            .store(in: &subscriptions)
        // Consent takes key status without activating the application. The panel
        // swallows Return, including keypad Enter. Other passive modes stay passive.
        viewModel.$mode
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in
                guard let self, self.viewModel.mode == mode else { return }
                if mode == .consent {
                    self.show(focusInput: false)
                } else if mode != .collapsed && !self.panel.isVisible {
                    self.show(focusInput: false)
                }
            }
            .store(in: &subscriptions)

        registerGlobalEscapeIfAvailable()
    }

    public func currentExclusionRect() -> CGRect? {
        panel.isVisible ? panel.frame : nil
    }

    public func show(on screen: NSScreen? = nil, focusInput: Bool = true) {
        let target = screen ?? preferredScreen()
        if let target {
            lastTargetScreenID = NotchMetrics.detect(for: target).displayId
        }
        viewModel.isVisible = true
        if focusInput, viewModel.activeConsent == nil {
            switch viewModel.mode {
            case .collapsed, .drawer:
                viewModel.transition(to: viewModel.mode, focusInput: true)
            case .streaming, .error:
                viewModel.selectedDrawerTab = "chat"
                viewModel.transition(to: .drawer, focusInput: true)
            default: break
            }
        }
        applyGeometry(animated: false, screen: target)
        panel.allowsKeyFocus = viewModel.mode.allowsKeyFocus
        if (focusInput || viewModel.mode == .consent) && panel.allowsKeyFocus {
            panel.rotOrderFront(makeKey: true)
        } else {
            panel.rotOrderFront()
        }
        onExclusionRectChanged?(panel.frame)
    }

    public func hide() {
        viewModel.collapse()
        panel.orderOut(nil)
        onExclusionRectChanged?(nil)
        syncModalState(mode: .collapsed, typing: false, turnActive: false)
    }

    public func toggle(on screen: NSScreen? = nil) {
        if panel.isVisible && (viewModel.mode != .collapsed || viewModel.isExpandedForTyping) {
            hide()
        } else {
            show(on: screen, focusInput: true)
        }
    }

    public func applyGeometry(animated: Bool, screen: NSScreen? = nil) {
        guard let target = screen ?? preferredScreen() else { return }
        let metrics = NotchMetrics.detect(for: target)
        let useNotch = NotchGeometry.useDynamicNotch(style: viewModel.displayStyle, metrics: metrics)
        if useNotch != lastDynamicNotch {
            mountContentView(useDynamicNotch: useNotch)
        }

        let targetFrame = NotchGeometry.frame(
            for: viewModel.mode,
            isExpandedForTyping: viewModel.isExpandedForTyping,
            hasContextStrip: !viewModel.whatRotSees.isEmpty,
            followUpCount: viewModel.followUps.count,
            metrics: metrics,
            style: viewModel.displayStyle
        )
        let wasConsent = panel.consentPresented
        panel.consentPresented = viewModel.mode == .consent
        panel.appearance = useNotch ? NSAppearance(named: .darkAqua) : nil
        panel.allowsKeyFocus = viewModel.mode.allowsKeyFocus
        if wasConsent, !panel.consentPresented, panel.isKeyWindow { panel.resignKey() }
        panel.ignoresMouseEvents = false // Frame is tightly cropped to visible pill/card bounds (C9)!

        if animated && !panel.consentPresented && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            panel.setFrame(targetFrame, display: true)
        }
        if panel.isVisible {
            onExclusionRectChanged?(targetFrame)
        }
    }

    private func mountContentView(useDynamicNotch: Bool) {
        lastDynamicNotch = useDynamicNotch
        let root = NotchShellView(model: viewModel, useDynamicNotch: useDynamicNotch)
        let hosting = NSHostingView(rootView: root)
        hosting.wantsLayer = true
        panel.contentView = hosting
        hostingView = hosting
    }

    private func preferredScreen() -> NSScreen? {
        if let id = lastTargetScreenID,
           let matched = NSScreen.screens.first(where: {
               ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id
           }) {
            return matched
        }
        return NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
    }

    private func handleEscape() {
        let wasVisible = panel.isVisible
        if viewModel.handleEscape() {
            if viewModel.mode == .collapsed && !viewModel.isExpandedForTyping && wasVisible {
                panel.orderOut(nil)
                onExclusionRectChanged?(nil)
            }
        }
    }

    private func syncModalState(mode: NotchMode, typing: Bool, turnActive: Bool) {
        guard let interceptor = inputInterceptor else { return }
        let modal = mode.modalState(isTypingFocused: typing && panel.isVisible, turnActive: turnActive)
        Task {
            await interceptor.setModalState(modal)
        }
    }

    private func registerGlobalEscapeIfAvailable() {
        guard let interceptor = inputInterceptor else { return }
        Task { [weak self] in
            let id = await interceptor.registerEscapeHandler { [weak self] in
                Task { @MainActor in
                    self?.handleEscape()
                }
            }
            await MainActor.run {
                self?.escapeRegistrationID = id
            }
        }
    }

    public func teardown() {
        if let id = escapeRegistrationID, let interceptor = inputInterceptor {
            Task { await interceptor.unregisterHandler(id: id) }
            escapeRegistrationID = nil
        }
        panel.orderOut(nil)
    }
}
