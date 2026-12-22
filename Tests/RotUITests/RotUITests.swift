import SwiftUI
import AppKit
import RotCore
@testable import RotUI
import CoreGraphics
import Foundation
import Testing

@Suite("RotUI Z-Order & Theme")
struct RotZOrderTests {
    @Test("Window levels enforce strict non-inverted stacking order")
    func zOrderMatrix() {
        #expect(RotWindowLevel.driveHUD > RotWindowLevel.notchPanel)
        #expect(RotWindowLevel.notchPanel > RotWindowLevel.lessonCard)
        #expect(RotWindowLevel.lessonCard > RotWindowLevel.overlayWindow)
        #expect(RotWindowLevel.overlayWindow > RotWindowLevel.ambientGlow)
        #expect(RotWindowLevel.ambientGlow > RotWindowLevel.settings)
        #expect(RotWindowLevel.standardCollectionBehavior.contains(.canJoinAllSpaces))
        #expect(RotWindowLevel.standardCollectionBehavior.contains(.fullScreenAuxiliary))
        #expect(RotWindowLevel.standardCollectionBehavior.contains(.ignoresCycle))
    }

    @Test("Adaptive theme tokens and DynamicNotchShape build cleanly")
    func themeBasics() {
        #expect(RotAppearance.allCases.count == 3)
        #expect(RotDisplayStyle.allCases.count == 3)
        let p = DynamicNotchShape().path(in: CGRect(x: 0, y: 0, width: 320, height: 54))
        #expect(!p.isEmpty)
        #expect(p.boundingRect.width > 0 && p.boundingRect.height > 0)
    }
}

@Suite("NotchPanel 8-State & Tight-Frame Math")
struct NotchGeometryAndStateTests {
    private let notchedMetrics = NotchMetrics(
        displayId: 1,
        screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 64, width: 1512, height: 886),
        notchRect: CGRect(x: 660, y: 950, width: 192, height: 32),
        hasPhysicalNotch: true
    )

    private let externalMetrics = NotchMetrics(
        displayId: 2,
        screenFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1055),
        notchRect: .zero,
        hasPhysicalNotch: false
    )

    @Test("All 8 modes produce tight frames anchored top-center (never full-screen!)")
    func tightFramesAllModes() {
        for mode in NotchMode.allCases {
            let fNotch = NotchGeometry.frame(
                for: mode,
                isExpandedForTyping: mode == .collapsed,
                hasContextStrip: false,
                metrics: notchedMetrics,
                style: .auto
            )
            #expect(fNotch.width <= 720)
            #expect(fNotch.height <= 500)
            #expect(abs(fNotch.maxY - notchedMetrics.screenFrame.maxY) <= 1.0)
            #expect(abs(fNotch.midX - notchedMetrics.notchRect.midX) <= 1.0)

            let fExt = NotchGeometry.frame(
                for: mode,
                isExpandedForTyping: mode == .collapsed,
                hasContextStrip: false,
                metrics: externalMetrics,
                style: .auto
            )
            #expect(fExt.width <= 720)
            #expect(fExt.height <= 500)
            #expect(abs(fExt.maxY - (externalMetrics.visibleFrame.maxY - 10)) <= 1.0)
            #expect(abs(fExt.midX - externalMetrics.visibleFrame.midX) <= 1.0)
        }
    }

    @Test("Floating bar override disables notch mode even on notched MacBook")
    func displayStyleOverride() {
        #expect(NotchGeometry.useDynamicNotch(style: .auto, metrics: notchedMetrics))
        #expect(!NotchGeometry.useDynamicNotch(style: .floatingBar, metrics: notchedMetrics))
        #expect(!NotchGeometry.useDynamicNotch(style: .dynamicNotch, metrics: externalMetrics))
    }

    @Test("Modal state priority never steals global Escape when idle")
    func modalStatePriority() {
        #expect(NotchMode.collapsed.modalState(isTypingFocused: false) == .none)
        #expect(NotchMode.collapsed.modalState(isTypingFocused: true) == .focusedRotWindow)
        #expect(NotchMode.consent.modalState(isTypingFocused: false) == .consent)
        #expect(NotchMode.thinking.modalState(isTypingFocused: false) == .thinkingOrSpeaking)
        #expect(NotchMode.listening.modalState(isTypingFocused: false) == .voiceOrDictation)
        #expect(NotchMode.drive.modalState(isTypingFocused: false) == .drive)
        #expect(NotchMode.drive.modalState(isTypingFocused: false) > NotchMode.listening.modalState(isTypingFocused: false))
    }

    @Test("didResignKey never destroys active listening, consent, streaming, thinking, drive, or drawer")
    func resignKeySafety() {
        #expect(NotchMode.collapsed.shouldDismissOnResignKey(hasDraftText: false))
        #expect(!NotchMode.collapsed.shouldDismissOnResignKey(hasDraftText: true))
        for sticky in [NotchMode.listening, .thinking, .streaming, .consent, .drive, .error, .drawer] {
            #expect(!sticky.shouldDismissOnResignKey(hasDraftText: false))
        }
    }

    @MainActor @Test
    func drawerKeepsEarlierDeltasAcrossReopening() {
        let vm = NotchViewModel()
        let tid = TurnID.new()
        vm.apply(EventEnvelope(seq: 1, sessionId: "s", turnId: tid, event: .turnStart(TurnStartPayload(
            turnId: tid, sessionId: "s", screenContext: .off, privacyMode: .localOnly
        ))))
        for (seq, delta) in ["first", " second", " third"].enumerated() {
            vm.apply(EventEnvelope(seq: UInt64(seq + 2), sessionId: "s", turnId: tid, event: .textDelta(TextDeltaPayload(
                turnId: tid, delta: delta, isFinal: false
            ))))
            vm.toggleDrawer()
            #expect(vm.mode == (seq == 1 ? .streaming : .drawer))
            #expect(vm.isTurnActive)
            if vm.mode == .drawer { #expect(vm.messages.map(\.text) == [vm.streamingText]) }
        }
        #expect(vm.messages.map(\.text) == ["first second third"])
        var stops = 0
        var closed: [TurnID] = []
        vm.onCancelActive = { stops += 1 }
        vm.onDismissReply = { closed.append($0) }
        vm.stopRequest()
        vm.stopRequest()
        #expect(stops == 1 && !vm.isTurnActive)
        #expect(vm.handleEscape())
        #expect(closed == [tid])
        #expect(vm.mode == .collapsed)
    }

    @MainActor
    @Test("NotchViewModel transitions cleanly across RotEvent stream & Escape denies consent")
    func eventTransitionsAndEscape() {
        let vm = NotchViewModel()
        let tid = TurnID.new()
        var deniedConsent = false
        var stoppedVoice = false
        vm.onConsentDecision = { _, d in deniedConsent = (d == .deny) }
        vm.onStopVoice = { stoppedVoice = true }

        vm.apply(EventEnvelope(seq: 1, sessionId: "s", turnId: tid, event: .turnStart(TurnStartPayload(
            turnId: tid, sessionId: "s", screenContext: .current, privacyMode: .localOnly
        ))))
        #expect(vm.mode == .thinking)

        vm.apply(EventEnvelope(seq: 2, sessionId: "s", turnId: tid, event: .textDelta(TextDeltaPayload(
            turnId: tid, delta: "Hello world", isFinal: false
        ))))
        #expect(vm.mode == .streaming)
        #expect(vm.streamingText == "Hello world")

        let req = ConsentRequest(
            turnId: tid,
            kind: .cloudShare,
            destination: "Gemini",
            payloadSummary: "Question + screenshot",
            riskTier: .t2Sensitive,
            includesScreen: true
        )
        #expect(!req.allowsSessionApproval)
        vm.apply(EventEnvelope(seq: 3, sessionId: "s", turnId: tid, event: .consentRequest(req)))
        #expect(vm.mode == .consent)
        #expect(vm.handleEscape())
        #expect(deniedConsent)
        #expect(vm.mode == .collapsed)

        vm.transition(to: .listening)
        #expect(vm.handleEscape())
        #expect(stoppedVoice)
        #expect(vm.mode == .collapsed)
    }

    @MainActor
    @Test("NotchPanel configures non-activating borderless flags properly")
    func notchPanelFlags() {
        let panel = NotchPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 48))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.styleMask.contains(.borderless))
        #expect(!panel.canBecomeMain)
        #expect(panel.level == RotWindowLevel.notchPanel.nsLevel)
        #expect(panel.sharingType == .none)
    }
}

@Suite("Buddy Cursor, Splines & Callout Layout Solver")
struct OverlayGeometryTests {
    @Test("Buddy Bézier path starts/ends exactly on anchor with (0,0) tip vertex")
    func buddyTipPrecision() {
        let start = CGPoint(x: 120, y: 200)
        let tip = CGPoint(x: 640, y: 410)
        let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let ctrl = BuddyPathMath.controlPoint(from: start, to: tip, bounds: bounds)
        let s0 = BuddyPathMath.evaluate(from: start, control: ctrl, to: tip, t: 0)
        let s1 = BuddyPathMath.evaluate(from: start, control: ctrl, to: tip, t: 1)
        #expect(hypot(s0.position.x - start.x, s0.position.y - start.y) < 0.001)
        #expect(hypot(s1.position.x - tip.x, s1.position.y - tip.y) < 0.001)

        let verts = BuddyPathMath.cursorTipRelativeVertices()
        #expect(verts.first == .zero)

        // Right-edge target must aim tail leftwards (cos < 0).
        let rightEdgeAngle = BuddyPathMath.approachAngle(forTip: CGPoint(x: 1505, y: 300), in: bounds)
        #expect(cos(rightEdgeAngle) < 0)
    }

    @Test("Catmull-Rom smoothing produces smooth cubic segments without crashing on short arrays")
    func splineSmoothing() {
        #expect(CatmullRomSmoothing.segments(for: []).isEmpty)
        #expect(CatmullRomSmoothing.segments(for: [CGPoint(x: 1, y: 1)]).isEmpty)
        #expect(CatmullRomSmoothing.segments(for: [.zero, CGPoint(x: 100, y: 50)]).count == 1)
        let segs = CatmullRomSmoothing.segments(for: [
            CGPoint(x: 0, y: 0), CGPoint(x: 30, y: 40), CGPoint(x: 70, y: 10), CGPoint(x: 110, y: 55)
        ])
        #expect(segs.count == 3)
        #expect(segs.last?.end == CGPoint(x: 110, y: 55))
    }

    @Test("CalloutLayoutEngine avoids targets, badges, NotchPanel, cards, and screen edges")
    func calloutNoOverlap() {
        let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let notchExclusion = CGRect(x: 500, y: 0, width: 512, height: 64)
        let cardExclusion = CGRect(x: 1050, y: 320, width: 440, height: 260)

        let inputs = (0..<8).map { i in
            let x = CGFloat(240 + (i % 4) * 200)
            let y = CGFloat(140 + (i / 4) * 140)
            return CalloutInput(
                id: "c\(i)",
                targetPoint: CGPoint(x: x, y: y),
                targetRect: CGRect(x: x - 18, y: y - 18, width: 36, height: 36),
                size: CGSize(width: 110, height: 30)
            )
        }
        let placed = CalloutLayoutEngine.solve(
            callouts: inputs,
            bounds: bounds,
            excludedRects: [notchExclusion, cardExclusion]
        )
        #expect(placed.count == inputs.count)

        for i in placed.indices {
            let f = placed[i].frame
            #expect(bounds.contains(f))
            #expect(!f.intersects(notchExclusion))
            #expect(!f.intersects(cardExclusion))
            for input in inputs {
                #expect(!f.intersects(input.targetRect))
            }
            for j in (i + 1)..<placed.count {
                #expect(!f.intersects(placed[j].frame))
            }
        }
    }

    @Test("Caption placement avoids full mark rects and excluded UI zones")
    func captionAvoidsAllMarks() {
        let size = CGSize(width: 1512, height: 982)
        let bottomMark = CGRect(x: 680, y: 880, width: 140, height: 70)
        #expect(CalloutLayoutEngine.shouldPlaceCaptionAtTop(markRects: [bottomMark], in: size))

        let topMark = CGRect(x: 680, y: 74, width: 140, height: 70)
        #expect(!CalloutLayoutEngine.shouldPlaceCaptionAtTop(markRects: [topMark], in: size))
    }

    @MainActor
    @Test("Multi-display OverlayWindow & AmbientGlowWindow enforce click-through and non-key")
    func overlayWindowFlags() throws {
        let screen = try #require(NSScreen.screens.first, "Overlay window tests require an attached display")
        let ov = OverlayWindow(screen: screen, displayId: 42)
        let gl = AmbientGlowWindow(screen: screen, displayId: 42)
        #expect(ov.displayId == 42)
        #expect(ov.ignoresMouseEvents && gl.ignoresMouseEvents)
        #expect(!ov.canBecomeKey && !ov.canBecomeMain)
        #expect(!gl.canBecomeKey && !gl.canBecomeMain)
        #expect(ov.sharingType == .none && gl.sharingType == .none)
        #expect(ov.level > gl.level)
    }
}

@Suite("Settings defaults")
struct SettingsDefaultsTests {
    @MainActor
    @Test("SettingsViewModel keeps all 8 panes and defaults to safe Local Only + 0 MB voice")
    func settingsDefaults() {
        let vm = SettingsViewModel()
        #expect(!SettingsPane.allCases.contains { $0.rawValue == "routines_drive" })
        #expect(SettingsPane.allCases.contains(.diagnostics))
        #expect(vm.privacyMode == .localOnly)
        #expect(!vm.optInLocalVoicePack)
        #expect(!vm.driveEnabled)
        #expect(vm.hotkeyPreset == .controlOption)
        vm.newBlockedApp = "com.example.bank"
        vm.addBlockedApp()
        #expect(vm.blockedApps.contains("com.example.bank"))
    }
}

@Suite("Consent layout")
struct ConsentLayoutTests {
    @MainActor @Test(arguments: [320, 500])
    func longDisclosureLeavesTheActionsVisible(width: Int) throws {
        let model = NotchViewModel()
        let request = ConsentRequest(kind: .cloudShare, destination: "Claude · " + String(repeating: "endpoint/", count: 20),
            payloadSummary: String(repeating: "A screen and attached file. ", count: 50),
            riskTier: .t1Reversible, includesScreen: true, scopeID: "scope")
        model.activeConsent = request
        let host = NSHostingView(rootView: ConsentChipView(model: model).frame(width: CGFloat(width), height: 142))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 142),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.frame = CGRect(x: 0, y: 0, width: width, height: 142)
        host.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(host)
        let scroll = try #require(views.compactMap { $0 as? NSScrollView }.first)
        let disclosure = scroll.convert(scroll.bounds, to: host)
        scroll.layoutSubtreeIfNeeded()
        let actions = views.compactMap { $0 as? NSButton }
        #expect(Set(actions.compactMap { $0.accessibilityLabel() }) == ["Allow session", "Allow once", "Cancel"])
        for action in actions {
            let bounds = action.convert(action.bounds, to: host)
            #expect(host.bounds.contains(bounds) && !bounds.intersects(disclosure))
            #expect(action.accessibilityRole() == .button)
            #expect(action.accessibilityHelp()?.isEmpty == false)
        }
        var decisions = [ConsentDecision]()
        model.onConsentDecision = { _, decision in decisions.append(decision) }
        let once = try #require(actions.first { $0.title == "Allow once" })
        #expect(once.keyEquivalent.isEmpty)
        _ = once.accessibilityPerformPress()
        #expect(decisions == [.allowOnce])
        #expect(host.bounds.contains(disclosure))
        #expect(disclosure.height >= 32)
        #expect(try #require(scroll.documentView).frame.height > disclosure.height)
        #expect(disclosure.minY >= 40 && host.bounds.height - disclosure.maxY >= 40)
    }
}

extension ConsentLayoutTests {
    @MainActor @Test func pendingDecisionOwnsEscapeAndCannotBeCoveredByDrawer() {
        let vm = NotchViewModel()
        let request = ConsentRequest(kind: .cloudShare, destination: "Test model", payloadSummary: "Question",
            riskTier: .t1Reversible, includesScreen: false)
        var decisions = [ConsentDecision]()
        vm.onConsentDecision = { _, decision in decisions.append(decision) }
        vm.quickActionsOpen = true
        vm.showWhatRotSees = true
        vm.apply(EventEnvelope(seq: 1, sessionId: "s", turnId: nil, event: .consentRequest(request)))
        #expect(!vm.quickActionsOpen && !vm.showWhatRotSees)
        vm.toggleDrawer()
        #expect(vm.mode == .consent)
        #expect(vm.handleEscape())
        #expect(decisions == [.deny])
        #expect(vm.activeConsent == nil)
    }

    @MainActor @Test func cannotGrantUndisclosedOrExpiredSharing() {
        for (target, summary, ttl) in [("", "Question", 60.0), ("Test", "  ", 60.0), ("Test", "Question", -1.0)] {
            let vm = NotchViewModel()
            var result: ConsentDecision?
            vm.onConsentDecision = { _, decision in result = decision }
            vm.activeConsent = ConsentRequest(kind: .cloudShare, destination: target, payloadSummary: summary,
                riskTier: .t1Reversible, includesScreen: false, ttlSeconds: ttl)
            vm.resolveConsent(.allowOnce)
            #expect(result == .deny)
        }
    }
}

extension ConsentLayoutTests {
    @MainActor @Test func panelConsumesReturnAndRoutesOnlyItsOwnShortcuts() throws {
        let panel = NotchPanel(contentRect: CGRect(x: 0, y: 0, width: 500, height: 300))
        var actions = 0, settings = 0
        panel.onQuickActions = { actions += 1 }
        panel.onSettings = { settings += 1 }
        func key(_ code: UInt16, _ text: String, command: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? [.command] : [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        panel.consentPresented = true
        for event in try [key(36, "\r"), key(76, "\u{3}"), key(40, "k", command: true), key(43, ",", command: true)] {
            #expect(panel.performKeyEquivalent(with: event))
        }
        #expect(actions == 0 && settings == 0)
        panel.consentPresented = false
        let palette = try key(40, "k", command: true), preferences = try key(43, ",", command: true)
        #expect(panel.performKeyEquivalent(with: palette))
        #expect(panel.performKeyEquivalent(with: preferences))
        #expect(actions == 1 && settings == 1)
    }

    @MainActor @Test func exactlyOnePrivacyItemIsChecked() {
        let status = StatusItemController()
        defer { NSStatusBar.system.removeStatusItem(status.statusItem) }
        for mode in PrivacyMode.allCases {
            status.update(status: .thinking, privacyMode: mode)
            let items = status.contextMenu().items.flatMap { $0.submenu?.items ?? [] }
            #expect(items.filter { $0.state == .on }.compactMap { $0.representedObject as? String } == [mode.rawValue])
        }
    }
}
