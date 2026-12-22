import AppKit
import RotCore
import SwiftUI
import Testing
@testable import RotUI

@MainActor
@Suite("Live session surfaces")
struct LivePanelTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)

    @Test("The emblem snaps to the nearest of three places and stays below the menu bar")
    func snapping() {
        #expect(LiveDock.nearest(to: 100, in: screen) == .left)
        #expect(LiveDock.nearest(to: 650, in: screen) == .center)
        #expect(LiveDock.nearest(to: 1300, in: screen) == .right)
        for dock in LiveDock.allCases {
            let frame = dock.frame(for: CGSize(width: 600, height: 200), in: screen)
            #expect(frame.maxY == screen.maxY)
            #expect(frame.minX >= screen.minX && frame.maxX <= screen.maxX)
        }
    }

    @Test("Notes sit beside their point without covering each other or the pill")
    func notePlacement() {
        let pill = CGRect(x: 640, y: 0, width: 160, height: 100)
        var taken = [pill]
        let points: [CGPoint?] = [CGPoint(x: 700, y: 60), CGPoint(x: 700, y: 60), CGPoint(x: 1435, y: 870), nil, nil, CGPoint(x: 700, y: 60)]
        for point in points {
            let size = CGSize(width: 320, height: 110)
            let rect = CGRect(origin: LiveNotePlacement.place(size: size, anchor: point, occupied: taken, bounds: screen), size: size)
            #expect(screen.contains(rect))
            #expect(!taken.contains { $0.intersects(rect) })
            if let point { #expect(!rect.contains(point)) }
            taken.append(rect)
        }
    }

    @Test("Reading time grows with the reply, within limits")
    func readingTime() {
        #expect(LiveViewModel.readingTime("Yes") == 4)
        #expect(LiveViewModel.readingTime(Array(repeating: "word", count: 30).joined(separator: " ")) > 10)
        #expect(LiveViewModel.readingTime(Array(repeating: "word", count: 900).joined(separator: " ")) == 30)
    }

    private func key(_ code: UInt16, _ characters: String = "\r") throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    private let request = ConsentRequest(kind: .driveAction, destination: "com.apple.mail", payloadSummary: "Send the reply to Kate",
                                         riskTier: .t2Sensitive, includesScreen: true)

    @Test("Return never approves a card, and nothing is approved without a click")
    func returnDoesNotApprove() throws {
        RotWindowPolicy.isHeadless = true
        let model = LiveViewModel()
        var answers: [ConsentDecision] = []
        var sent: [String] = []
        model.onConsent = { answers.append($1) }
        model.onSubmit = { sent.append($0) }
        model.isTyping = true
        model.consent = request
        #expect(!model.isTyping)
        let panel = LivePanel(model: model)
        for code in [UInt16(36), 76] {
            #expect(panel.performKeyEquivalent(with: try key(code)))
            panel.sendEvent(try key(code))
        }
        model.draft = "yes"
        model.submit()
        #expect(answers.isEmpty && sent.isEmpty && model.consent != nil)
        model.answer(.allowOnce)
        #expect(answers == [.allowOnce] && model.consent == nil)
    }

    @Test("Escape clears the draft first, then closes the field")
    func escapeOrder() throws {
        RotWindowPolicy.isHeadless = true
        let model = LiveViewModel()
        var changes: [Bool] = []
        model.onTypingChanged = { changes.append($0) }
        model.isTyping = true
        model.draft = "hello"
        let panel = LivePanel(model: model)
        panel.sendEvent(try key(53, "\u{1b}"))
        #expect(model.draft.isEmpty && model.isTyping)
        panel.sendEvent(try key(53, "\u{1b}"))
        #expect(!model.isTyping && changes == [true, false])
    }

    @Test("Only typing lets the panel take the keyboard, and submit keeps the field open")
    func typing() {
        RotWindowPolicy.isHeadless = true
        let model = LiveViewModel()
        let controller = LivePanelController(model: model, defaults: UserDefaults(suiteName: "rot.live.tests")!)
        controller.show(on: nil)
        #expect(controller.isVisible && !controller.panel.canBecomeKey && controller.panel.sharingType == .none)
        var sent: [String] = []
        model.onSubmit = { sent.append($0) }
        model.isTyping = true
        model.draft = "  open mail "
        model.submit()
        #expect(controller.panel.canBecomeKey && sent == ["open mail"] && model.draft.isEmpty && model.isTyping)
        controller.hide()
        #expect(!controller.isVisible && !model.isTyping)
    }

    @Test("The window fits what is shown, and notes and the cursor stay out of the way")
    func windows() async throws {
        RotWindowPolicy.isHeadless = true
        let model = LiveViewModel()
        let controller = LivePanelController(model: model, defaults: UserDefaults(suiteName: "rot.live.tests")!)
        let screen = try #require(NSScreen.screens.first)
        var rects: [CGRect] = []
        controller.onExclusionRectsChanged = { rects = $0 }
        controller.show(on: screen)
        func settle() async throws {
            controller.panel.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(900))
        }
        try await settle()
        let bare = controller.panel.frame
        #expect(bare.width < 260 && bare.height < 200, "\(bare)")
        model.reply = "Yes, I can hear you"
        try await settle()
        #expect(controller.panel.frame.height > bare.height + 50, "\(controller.panel.frame)")
        #expect(abs(controller.panel.frame.midX - screen.visibleFrame.midX) <= 1)
        let id = try #require(screen.liveDisplayID)
        controller.addNote(id: "a", text: "Leah asks if you can join.", at: .clamped(x: 0.5, y: 0.5), displayId: id)
        controller.addNote(id: "b", text: "Kate wants a new pass.", at: .clamped(x: 0.5, y: 0.5), displayId: id)
        #expect(rects.count == 3 && !rects[1].intersects(rects[2]), "\(rects)")
        controller.moveAgentCursor(to: CGPoint(x: 200, y: 100), on: id, duration: 0)
        #expect(controller.cursor.panel.ignoresMouseEvents)
        #expect(controller.cursor.panel.frame.minX == 200 - LiveCursorView.tip.x)
        #expect(controller.cursor.panel.frame.maxY == screen.frame.maxY - 100 + LiveCursorView.tip.y)
        controller.clearNotes()
        controller.hide()
        #expect(rects.isEmpty)
    }

    @Test("A confirm card names its action from the intent, not from the typed text")
    func consentWords() {
        #expect(LiveConsentWords(request).action == "Send")
        let typed = ConsentRequest(kind: .driveAction, destination: "x", payloadSummary: "Type into the field — text: \"delete everything\"",
                                   riskTier: .t2Sensitive, includesScreen: true)
        #expect(LiveConsentWords(typed).action == "Continue")
    }

    @Test("Reply colours accept names and hex")
    func colors() {
        #expect(NSColor.live("Red") == .systemRed)
        #expect(NSColor.live("#fff")?.isLight == true)
        #expect(NSColor.live("#12345g") == nil && NSColor.live("sparkly") == nil)
    }

    // MARK: - Pictures, only when a folder is given

    @Test("Pictures of every state", .enabled(if: ProcessInfo.processInfo.environment["ROT_LIVE_PICS"] != nil))
    func pictures() throws {
        RotWindowPolicy.isHeadless = true
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ROT_LIVE_PICS"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func model(_ phase: LivePhase, _ setup: (LiveViewModel) -> Void = { _ in }) -> LiveViewModel {
            let model = LiveViewModel()
            model.phase = phase
            setup(model)
            return model
        }
        let states: [(String, LiveViewModel)] = [
            ("listening", model(.listening) { $0.reply = "Yes, I can hear you" }),
            ("working-big-red", model(.working) { $0.reply = "Yes, I can hear you"; $0.replyStyle = LiveTextStyle(scale: 2.4, color: "red") }),
            ("caption", model(.speaking) { $0.caption = LiveCaption(text: "Oil comes up the well under its own pressure, and pumps help when that drops.", spoken: 7) }),
            ("idle", model(.listening) { $0.level = 0.8 }),
            ("partial", model(.listening) { $0.partial = "Can you summarise the last three emails from Kate and tell me what she needs" }),
            ("thinking", model(.thinking)),
            ("paused", model(.paused)),
            ("long", model(.working) { $0.reply = Array(repeating: "Leah suggests an Oregon Coast Trail section and asks if you can join. Most June weekends work for her.", count: 5).joined(separator: " ") }),
            ("muted", model(.muted)),
            ("typing", model(.muted) { $0.isTyping = true }),
            ("typing-draft", model(.listening) { $0.isTyping = true; $0.draft = "Make the reply shorter" }),
            ("consent", model(.confirming) { $0.consent = ConsentRequest(kind: .driveAction, destination: "com.apple.mail", payloadSummary: "Send your reply “The new pass will be ready Thursday.” to Kate Brown", riskTier: .t2Sensitive, includesScreen: false) }),
            ("error", model(.paused) { $0.error = AppError(code: .noProviderConfigured, userMessage: "I couldn't reach your AI model.", suggestedAction: "Open Settings → Models & Keys.") })
        ]
        func save(_ view: some View, _ name: String) throws {
            let renderer = ImageRenderer(content: view.environment(\.liveStill, true))
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("\(name).png"))
        }
        for (name, model) in states {
            let tall = name == "long" || name == "consent"
            for (suffix, document) in [("wall", false), ("doc", true)] {
                try save(ZStack(alignment: .top) {
                    Backdrop(document: document)
                    LiveStackView(model: model)
                }.frame(width: 680, height: tall ? 400 : 260, alignment: .top).clipped(), "\(name)-\(suffix)")
            }
        }
        for (suffix, document) in [("wall", false), ("doc", true)] {
            let cursor = LiveCursorState()
            try save(ZStack(alignment: .topLeading) {
                Backdrop(document: document)
                LiveStackView(model: model(.listening)).frame(width: 900)
                RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.96)).shadow(radius: 20)
                    .frame(width: 400, height: 260).offset(x: 110, y: 170)
                LiveNoteView(text: "Leah: Suggests an Oregon Coast Trail section and asks if you can join. Most June weekends work for her.")
                    .frame(width: 338).offset(x: 530, y: 165)
                LiveNoteView(text: "Kate: The client likes the concert-visual direction but wants more color options and animation variation. She asks for a new pass ASAP.", hovering: true)
                    .frame(width: 338).offset(x: 530, y: 300)
                LiveCursorView(state: cursor).offset(x: 260, y: 290)
            }.frame(width: 900, height: 470, alignment: .topLeading), "notes-\(suffix)")

            let overlay = DisplayOverlayState()
            func mark(_ id: String, _ kind: DrawMarkKind, _ x: Double, _ y: Double, end: (Double, Double)? = nil, rect: CGRect? = nil, label: String? = nil) -> DrawMark {
                DrawMark(id: id, turnId: TurnID(rawValue: "t"), displayId: 1, kind: kind, anchor: .clamped(x: x, y: y),
                         end: end.map { .clamped(x: $0.0, y: $0.1) },
                         rect: rect.flatMap { NormalizedRect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }, label: label)
            }
            overlay.marks = [
                mark("ring", .circle, 0.2, 0.3, rect: CGRect(x: 0.08, y: 0.22, width: 0.2, height: 0.18), label: "Export button"),
                mark("arrow", .arrow, 0.38, 0.72, end: (0.58, 0.44), label: "Drag it here"),
                mark("box", .box, 0.7, 0.3, rect: CGRect(x: 0.66, y: 0.2, width: 0.24, height: 0.22)),
                mark("point", .point, 0.8, 0.72)
            ]
            try save(ZStack {
                Backdrop(document: document)
                Marks(state: overlay)
            }.frame(width: 700, height: 380), "marks-\(suffix)")
        }
    }
}

private struct Marks: View {
    let state: DisplayOverlayState
    // Reduce Motion draws marks finished, which a still picture needs.
    var body: some View { OverlayCanvasView(state: state).environment(\._accessibilityReduceMotion, true) }
}

private struct Backdrop: View {
    let document: Bool
    var body: some View {
        if document {
            ZStack(alignment: .topLeading) {
                Color.white
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(0..<16, id: \.self) { row in
                        Capsule().fill(Color(white: 0.86)).frame(width: [520, 600, 470, 560][row % 4], height: 8)
                    }
                }.padding(36)
            }
        } else {
            ZStack {
                LinearGradient(colors: [Color(red: 0.34, green: 0.6, blue: 0.74), Color(red: 0.73, green: 0.75, blue: 0.86), Color(red: 0.91, green: 0.85, blue: 0.69), Color(red: 0.2, green: 0.6, blue: 0.86)], startPoint: .top, endPoint: .bottom)
                Ellipse().fill(Color(red: 0.08, green: 0.3, blue: 0.75).opacity(0.7)).frame(width: 500, height: 90).blur(radius: 30).offset(x: -100, y: 90)
                Ellipse().fill(Color(red: 1, green: 0.7, blue: 0.5).opacity(0.6)).frame(width: 300, height: 200).blur(radius: 50).offset(x: 180, y: -20)
            }
        }
    }
}
