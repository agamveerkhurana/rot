import AppKit
import CoreGraphics
import Foundation
import os
import Testing
import RotCore
@testable import RotDrive

private typealias Log = OSAllocatedUnfairLock<[String]>

private let area = NormalizedRect(x: 0.2, y: 0.3, width: 0.1, height: 0.05)!
private func button(_ title: String) -> AXElementSnapshot {
    AXElementSnapshot(ref: "@e1", role: "AXButton", title: title, label: title, rect: area, displayId: 1)
}
private func click(_ intent: String = "Click it") -> DriveActionProposal {
    DriveActionProposal(action: DriveAction(kind: .click, point: area.center), intent: intent)
}
private let done = DriveActionProposal(action: DriveAction(kind: .done, declaredRisk: .t0Read), intent: "Done")

/// Runs `on(n)` while the nth plan is being made.
private actor HookPlanner: DrivePlanning {
    let steps: [DriveActionProposal]
    let on: @Sendable (Int) async -> Void
    let picture: Bool
    private(set) var goals: [String] = []
    private(set) var observations: [DriveObservation] = []
    var needsPicture: Bool { picture }

    init(_ steps: [DriveActionProposal], picture: Bool = true, on: @escaping @Sendable (Int) async -> Void = { _ in }) {
        (self.steps, self.picture, self.on) = (steps, picture, on)
    }

    func nextStep(goal: String, observation: DriveObservation, history: [DriveTimelineEntry], remainingSteps: Int) async throws -> DriveActionProposal {
        let call = goals.count
        goals.append(goal)
        observations.append(observation)
        await on(call)
        // A script position follows the steps already recorded, so a discarded plan is made again.
        return history.count < steps.count ? steps[history.count] : done
    }
}

private struct Rig {
    let sink = MockEventSink()
    let vision = MockVisionService(frames: (1...9).map { Data([UInt8($0)]) })
    let ax: MockAXLayer
    let handback: HandbackController

    init(_ elements: [AXElementSnapshot] = []) {
        ax = MockAXLayer(elements: elements)
        handback = HandbackController(sessionTag: sink.sessionTag, interceptor: MockInputInterceptor())
    }

    func coordinator(_ planner: any DrivePlanning, ui: (any DriveUIReporting)? = nil, _ set: (inout DriveConfiguration) -> Void = { _ in }) -> DriveCoordinator {
        var config = DriveConfiguration(maxSteps: 6, enableCursorGlide: false, enablePreviewMode: false, pauseIdleTimeoutSeconds: 10)
        set(&config)
        return DriveCoordinator(planner: planner, vision: vision, eventSink: sink, appLayer: MockAppLayer(), axLayer: ax,
                                handback: handback, uiReporter: ui, config: config)
    }

    var actions: [String] { get async { await sink.actions.filter { $0 != "release_all" } } }
}

private func until(_ condition: () async -> Bool) async {
    for _ in 0..<500 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Timed out")
}

@Suite("Live driving", .timeLimit(.minutes(1)))
struct DriveLiveTests {
    @Test func aRecentLookStartsTheRunAndAStaleOneDoesNot() async throws {
        for (wait, sameWindow, captures) in [(0, true, 1), (2_100, true, 2), (0, false, 2)] {
            let rig = Rig()
            let planner = HookPlanner([])
            let coordinator = rig.coordinator(planner)
            let look = try await coordinator.look()
            try await Task.sleep(for: .milliseconds(wait))
            if !sameWindow { await rig.ax.setFront(FrontmostWindowInfo(pid: 999, bundleId: "com.apple.Notes", appName: "Notes", windowTitle: "Other")) }
            _ = try await coordinator.executeGoal("Tidy up", startingFrom: look) { _ in .deny }
            #expect(await rig.vision.captureCount == captures)
            #expect(await planner.observations.first?.observationId == look.observationId || captures == 2)
        }
    }

    @Test func aLookTheCoordinatorDidNotTakeIsNotUsed() async throws {
        let rig = Rig()
        let other = try await rig.coordinator(HookPlanner([])).look()
        _ = try await rig.coordinator(HookPlanner([])).executeGoal("Tidy up", startingFrom: other) { _ in .deny }
        #expect(await rig.vision.captureCount == 2)
    }

    @Test(arguments: [false, true]) func amendReachesPlanningAndTheNamedAppCheck(amended: Bool) async throws {
        let open = DriveActionProposal(action: DriveAction(kind: .openApp, targetAppBundleId: "com.example.slackmacgap"), intent: "Open the app")
        let rig = Rig()
        let holder = OSAllocatedUnfairLock<DriveCoordinator?>(initialState: nil)
        let planner = HookPlanner([open]) { call in
            if call == 0, amended { await holder.withLock { $0 }?.amend(goal: "and open Slackmacgap") }
        }
        let coordinator = rig.coordinator(planner)
        holder.withLock { $0 = coordinator }
        let asked = Log(initialState: [])
        _ = try await coordinator.executeGoal("Tidy up") { _ in asked.withLock { $0.append("asked") }; return .deny }
        #expect(asked.withLock { $0.count } == (amended ? 0 : 1))
        if amended { #expect(await planner.goals[1] == "Tidy up\nand open Slackmacgap") }
    }

    @Test func aPausedRunNeverActsAndResumesOnlyAfterQuiet() async throws {
        let rig = Rig()
        let handback = rig.handback
        let planner = HookPlanner([click()]) { call in
            if call == 0 { handback.triggerPause(.userClick) }
        }
        let coordinator = rig.coordinator(planner) { $0.autoResumeSeconds = 0.4 }
        let start = ContinuousClock.now
        let run = Task { try await coordinator.executeGoal("Tidy up") { _ in .deny } }
        // Keep typing for 0.6 s: every key restarts the wait.
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(100))
            handback.registerExternalEvent(kind: .keyDown, sourceUserData: 0)
            #expect(await rig.actions.isEmpty)
            #expect(await planner.goals.count == 1)
        }
        let summary = try await run.value
        #expect(summary.state == .succeeded)
        #expect(ContinuousClock.now - start >= .milliseconds(1_000))
        // The plan made before the pause was thrown away and made again from a fresh look.
        #expect(await rig.actions.count == 1)
        let seen = await planner.observations.map(\.observationId)
        #expect(seen.count >= 2 && seen[0] != seen[1])
    }

    @Test(arguments: [DriveInterruptSignal.escape, .secureInput, .tapDisabled, .manualPause])
    func onlyTheUsersOwnInputResumesByItself(signal: DriveInterruptSignal) async throws {
        for afterAClick in [false, true] {
            let rig = Rig()
            let handback = rig.handback
            let planner = HookPlanner([click()]) { call in
                guard call == 0 else { return }
                if afterAClick { handback.triggerPause(.userClick) }
                handback.triggerPause(signal)
            }
            let coordinator = rig.coordinator(planner) { $0.autoResumeSeconds = 0.1 }
            let run = Task { try await coordinator.executeGoal("Tidy up") { _ in .deny } }
            try await Task.sleep(for: .milliseconds(500))
            #expect(await coordinator.currentState() == .pausedUser)
            #expect(await rig.actions.isEmpty)
            await coordinator.stop()
            #expect(try await run.value.state == .cancelled)
        }
    }

    @Test func itDoesNotResumeWhileAnotherAppIsInFront() async throws {
        let rig = Rig()
        let (handback, ax) = (rig.handback, rig.ax)
        let notes = await ax.front
        let planner = HookPlanner([]) { call in
            guard call == 0 else { return }
            await ax.setFront(FrontmostWindowInfo(pid: 2, bundleId: "com.example.other", appName: "Other", windowTitle: "Chat"))
            handback.triggerPause(.userClick)
        }
        let coordinator = rig.coordinator(planner) { $0.autoResumeSeconds = 0.1 }
        let run = Task { try await coordinator.executeGoal("Tidy up") { _ in .deny } }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await coordinator.currentState() == .pausedUser)
        await ax.setFront(notes)
        #expect(try await run.value.state == .succeeded)
    }

    @Test(arguments: [
        click("Press it again"),
        DriveActionProposal(action: DriveAction(kind: .axPress), intent: "Press the button", targetRef: "@e1"),
        DriveActionProposal(action: DriveAction(kind: .axPress, axLabel: "Send"), intent: "Use the menu", axMenuPath: ["Message", "Send"]),
        DriveActionProposal(action: DriveAction(kind: .hotkey, keys: ["cmd", "return"]), intent: "Send it with the keyboard")
    ]) func aDeclinedStepIsNotRetriedInAnotherForm(again: DriveActionProposal) async throws {
        let rig = Rig([button("Send")])
        let asked = Log(initialState: [])
        let coordinator = rig.coordinator(HookPlanner([click(), again])) { $0.continuesAfterRefusal = true }
        let summary = try await coordinator.executeGoal("Tidy up") { _ in asked.withLock { $0.append("asked") }; return .deny }
        #expect(asked.withLock { $0.count } == 1)
        #expect(await rig.actions.isEmpty)
        #expect(await rig.ax.pressed.isEmpty)
        #expect(await coordinator.currentTimeline().map(\.status) == [.blocked, .blocked])
        #expect(summary.state == .succeeded && summary.message.contains("did not work"))
    }

    @Test func afterADeclineAnUnreadableStepAsksAgainAndASafeOneDoesNot() async throws {
        let rig = Rig([button("Send")])
        let asked = Log(initialState: [])
        let other = DriveActionProposal(action: DriveAction(kind: .hotkey, keys: ["return"]), intent: "Next")
        let scroll = DriveActionProposal(action: DriveAction(kind: .scroll, scrollDelta: NormalizedPoint(x: 0.5, y: 0.5)), intent: "Scroll")
        let coordinator = rig.coordinator(HookPlanner([click(), scroll, other])) { $0.continuesAfterRefusal = true }
        _ = try await coordinator.executeGoal("Tidy up") { request in asked.withLock { $0.append(request.payloadSummary) }; return .deny }
        #expect(asked.withLock { $0.count } == 2)
        #expect(await rig.actions.count == 1)
    }

    @Test(arguments: [false, true]) func aBlockedOrInvalidStepEndsTheRunOnlyByDefault(continues: Bool) async throws {
        let blocked = DriveActionProposal(action: DriveAction(kind: .hotkey, keys: ["cmd", "ctrl", "q"]), intent: "Lock")
        let invalid = DriveActionProposal(action: DriveAction(kind: .typeText), intent: "Type nothing")
        for step in [blocked, invalid] {
            let rig = Rig()
            let coordinator = rig.coordinator(HookPlanner([step])) { $0.continuesAfterRefusal = continues }
            #expect(try await coordinator.executeGoal("Tidy up") { _ in .deny }.state == (continues ? .succeeded : .failed))
            #expect(await rig.actions.isEmpty)
        }
    }

    @Test func aPictureIsSkippedOnlyWhenThePlannerDoesNotNeedIt() async throws {
        for (needs, captures) in [(true, 2), (false, 2)] {
            let rig = Rig()
            let planner = HookPlanner([click()], picture: needs)
            _ = try await rig.coordinator(planner) { $0.lightweightObservation = true }.executeGoal("Tidy up") { _ in .deny }
            #expect(await rig.vision.captureCount == (needs ? captures : 1))
            #expect(await planner.observations.last?.jpegData == nil ? !needs : needs)
        }
    }

    @Test func thePointerIsReportedBeforeItMovesAndWhenItPresses() async throws {
        struct Cursor: DriveUIReporting {
            let log = Log(initialState: [])
            func onCursorGlide(_ sample: CursorGlideSample) async {}
            func onActionPreview(proposal: DriveActionProposal, targetRect: NormalizedRect?) async {}
            func onTimelineEntry(_ entry: DriveTimelineEntry) async {}
            func onRunStateChanged(_ state: JobState, detail: String) async {}
            func onPointerGlide(to point: CGPoint, displayId: CGDirectDisplayID, durationMs: Int) async {
                log.withLock { $0.append((120...260).contains(durationMs) ? "glide" : "glide \(durationMs)") }
            }
            func onPointerPress(at point: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, clickCount: Int) async {
                log.withLock { $0.append("press") }
            }
        }
        let rig = Rig()
        let cursor = Cursor()
        _ = try await rig.coordinator(HookPlanner([click()]), ui: cursor) { $0.scaleGlideByDistance = true }.executeGoal("Tidy up") { _ in .deny }
        #expect(cursor.log.withLock { $0 } == ["glide", "press"])
    }

    /// The paste runs against a private pasteboard with no keystroke: nothing real is typed.
    @Test @MainActor func quickPastesGiveTheUserTheirClipboardBack() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let types = ["public.utf8-plain-text", "test.rot.b", "test.rot.a"].map { NSPasteboard.PasteboardType($0) }
        let item = NSPasteboardItem()
        for type in types { item.setData(Data(type.rawValue.utf8), forType: type) }
        try #require(board.writeObjects([item]))
        let before = try #require(board.pasteboardItems?.first).types
        let paster = ClipboardPaster(clipboard: SystemClipboard(pasteboard: board), restoreAfter: .milliseconds(200), spacing: .milliseconds(50))
        let name = board.name
        for text in ["first piece", "second piece"] {
            try await paster.paste(text) {
                // A slow app reads well after the keystroke and must still find the new text.
                try await Task.sleep(for: .milliseconds(20))
                await MainActor.run { #expect(NSPasteboard(name: name).string(forType: .string) == text) }
            }
        }
        #expect(board.string(forType: .string) == "second piece")
        try await Task.sleep(for: .milliseconds(600))
        #expect(board.pasteboardItems?.first?.types == before)
        #expect(board.data(forType: types[1]) == Data(types[1].rawValue.utf8))
    }
}

// MARK: - Speed over fakes with realistic delays

private actor SlowVision: VisionServicing {
    let inner = MockVisionService(frames: (1...9).map { Data([UInt8($0)]) })
    func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode) async throws -> CapturedFrame {
        try await Task.sleep(for: .milliseconds(150))
        return try await inner.capture(displayId: displayId, mode: mode)
    }
    func ground(target: String, in frame: CapturedFrame) async throws -> [GroundCandidate] { [] }
}

private actor SlowAX: AXActionProviding {
    let inner = MockAXLayer()
    func frontmostWindow() async -> FrontmostWindowInfo? { await inner.front }
    func snapshotElements(displayId: CGDirectDisplayID, displayBoundsCG: CGRect, maxNodes: Int) async -> [AXElementSnapshot] {
        try? await Task.sleep(for: .milliseconds(150))
        return []
    }
    func pressElement(ref: String?, label: String?, role: String?, pid: pid_t?) async -> Result<Void, AppError> { .success(()) }
    func setElementValue(_ text: String, ref: String?, label: String?, role: String?, pid: pid_t?) async -> Result<Void, AppError> { .success(()) }
    func pressMenuPath(_ path: [String], pid: pid_t?) async -> Result<Void, AppError> { .success(()) }
    func enableManualAccessibility(pid: pid_t, bundleId: String?) async {}
    func clickPoint(_ point: CGPoint, ref: String?) async -> Result<CGPoint, AppError> { .success(point) }
}

private actor TimedPlanner: DrivePlanning {
    let picture: Bool
    var needsPicture: Bool { picture }
    private var replied: ContinuousClock.Instant?
    private(set) var gaps: [Duration] = []
    init(picture: Bool) { self.picture = picture }
    func nextStep(goal: String, observation: DriveObservation, history: [DriveTimelineEntry], remainingSteps: Int) async throws -> DriveActionProposal {
        if let replied { gaps.append(.now - replied) }
        replied = .now
        return history.count < 3 ? click("Step \(history.count)") : done
    }
}

/// Glides take their real time.
private final class SlowSink: EventSink {
    let sessionTag: Int64 = 7
    var currentMouseLocation: CGPoint { .zero }
    var isSecureInputEnabled: Bool { false }
    func displayBounds(for displayId: CGDirectDisplayID) async -> (bounds: CGRect, scale: Double)? { nil }
    func moveCursor(to point: CGPoint, displayId: CGDirectDisplayID, glideSteps: Int, durationMs: Int, isCancelled: @escaping @Sendable () -> Bool, onFrame: (@Sendable (CursorGlideSample) -> Void)?) async throws {
        try await Task.sleep(for: .milliseconds(durationMs))
    }
    func click(at point: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, clickCount: Int, holdMs: Int) async throws {
        try await Task.sleep(for: .milliseconds(holdMs))
    }
    func drag(from start: CGPoint, to end: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, durationMs: Int, isCancelled: @escaping @Sendable () -> Bool) async throws {}
    func scroll(at point: CGPoint?, displayId: CGDirectDisplayID, dx: Double, dy: Double, unit: DriveScrollUnit, ticks: Int, isCancelled: @escaping @Sendable () -> Bool) async throws {}
    func typeText(_ text: String, preferClipboard: Bool, isCancelled: @escaping @Sendable () -> Bool) async throws {}
    func pressHotkey(key: String, modifiers: [String]) async throws {}
    func releaseAllInputs() async {}
}

@Test(.timeLimit(.minutes(1))) func timeBetweenPlannerCalls() async throws {
    func measure(fast: Bool, picture: Bool = true) async throws -> Int {
        let planner = TimedPlanner(picture: picture)
        let sink = SlowSink()
        // "Today" is what DriveSession passes now: a 450 ms settle and a 280 ms preview.
        let config = DriveConfiguration(
            previewDurationMs: fast ? 0 : 280, settleMs: 450, adaptiveSettle: fast, concurrentObservation: fast,
            lightweightObservation: fast, scaleGlideByDistance: fast)
        let coordinator = DriveCoordinator(
            planner: planner, vision: SlowVision(), eventSink: sink, appLayer: MockAppLayer(), axLayer: SlowAX(),
            handback: HandbackController(sessionTag: sink.sessionTag, interceptor: MockInputInterceptor()), config: config)
        _ = try await coordinator.executeGoal("Tidy up") { _ in .deny }
        let gaps = await planner.gaps
        return Int(gaps.reduce(.zero, +) / .milliseconds(1)) / max(1, gaps.count)
    }
    let today = try await measure(fast: false)
    let fast = try await measure(fast: true)
    let light = try await measure(fast: true, picture: false)
    print("BENCH ms between planner calls: today \(today), fast \(fast), fast without picture \(light)")
    #expect(fast < today && light <= fast + 20)
}

// MARK: - Following the run's own steps, and Stop at any moment

private let notesApp = FrontmostWindowInfo(pid: 999, bundleId: "com.apple.Notes", appName: "Notes", windowTitle: "Draft")
private let otherApp = FrontmostWindowInfo(pid: 2, bundleId: "com.example.other", appName: "Other", windowTitle: "Chat")

/// The picture names no app, so the front window decides. `during` runs while each look is being taken.
private actor AnyVision: VisionServicing {
    let during: @Sendable (Int) async -> Void
    private(set) var count = 0
    init(_ during: @escaping @Sendable (Int) async -> Void = { _ in }) { self.during = during }
    func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode) async throws -> CapturedFrame {
        let call = count
        count += 1
        await during(call)
        let inner = MockVisionService(frames: [Data([UInt8(call % 250)])], bundleId: "")
        let frame = try await inner.capture(displayId: displayId, mode: mode)
        let envelope = CaptureEnvelope(displayId: 1, logicalFrameCG: frame.envelope.logicalFrameCG,
                                       capturePixels: frame.envelope.capturePixels, backingScaleFactor: 2)
        return CapturedFrame(envelope: envelope, jpegData: frame.jpegData)
    }
    func ground(target: String, in frame: CapturedFrame) async throws -> [GroundCandidate] { [] }
}

/// A click that opens another app.
private actor OpeningSink: EventSink {
    nonisolated let sessionTag: Int64 = 9
    let ax: MockAXLayer
    let onClick: @Sendable () -> Void
    private(set) var clicks = 0
    private(set) var keys = 0
    let opens: FrontmostWindowInfo
    init(_ ax: MockAXLayer, opens: FrontmostWindowInfo = otherApp, onClick: @escaping @Sendable () -> Void = {}) {
        (self.ax, self.opens, self.onClick) = (ax, opens, onClick)
    }
    var currentMouseLocation: CGPoint { .zero }
    var isSecureInputEnabled: Bool { false }
    func displayBounds(for displayId: CGDirectDisplayID) async -> (bounds: CGRect, scale: Double)? { nil }
    func moveCursor(to point: CGPoint, displayId: CGDirectDisplayID, glideSteps: Int, durationMs: Int, isCancelled: @escaping @Sendable () -> Bool, onFrame: (@Sendable (CursorGlideSample) -> Void)?) async throws {}
    func click(at point: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, clickCount: Int, holdMs: Int) async throws {
        clicks += 1
        await ax.setFront(opens)
        onClick()
    }
    func drag(from start: CGPoint, to end: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, durationMs: Int, isCancelled: @escaping @Sendable () -> Bool) async throws {}
    func scroll(at point: CGPoint?, displayId: CGDirectDisplayID, dx: Double, dy: Double, unit: DriveScrollUnit, ticks: Int, isCancelled: @escaping @Sendable () -> Bool) async throws {}
    func typeText(_ text: String, preferClipboard: Bool, isCancelled: @escaping @Sendable () -> Bool) async throws { keys += 1 }
    func pressHotkey(key: String, modifiers: [String]) async throws { keys += 1 }
    func releaseAllInputs() async {}
}

private func follower(_ planner: any DrivePlanning, ax: MockAXLayer, sink: any EventSink, vision: any VisionServicing = AnyVision(),
                      handback: HandbackController, follows: Bool = true, settleMs: Int = 0) -> DriveCoordinator {
    DriveCoordinator(
        planner: planner, vision: vision, eventSink: sink, appLayer: MockAppLayer(), axLayer: ax, handback: handback,
        config: DriveConfiguration(maxSteps: 6, enableCursorGlide: false, enablePreviewMode: false, pauseIdleTimeoutSeconds: 10,
                                   settleMs: settleMs, adaptiveSettle: settleMs > 0, autoResumeSeconds: 0.2, followsOwnSteps: follows))
}

private func makeHandback() -> HandbackController {
    HandbackController(sessionTag: 9, interceptor: MockInputInterceptor())
}

@Suite("Following and stopping", .timeLimit(.minutes(1)))
struct DriveFollowTests {
    @Test(arguments: [(true, false), (false, false), (true, true)])
    func anAppItsOwnClickOpenedIsCarriedOnInto(follows: Bool, userTouched: Bool) async throws {
        let ax = MockAXLayer()
        let handback = makeHandback()
        let sink = OpeningSink(ax) { if userTouched { handback.triggerPause(.userClick) } }
        let planner = HookPlanner([click()])
        let coordinator = follower(planner, ax: ax, sink: sink, handback: handback, follows: follows)
        let run = Task { try await coordinator.executeGoal("Tidy up") { _ in .deny } }
        if follows && !userTouched {
            #expect(try await run.value.state == .succeeded)
        } else {
            try await Task.sleep(for: .milliseconds(500))
            #expect(await coordinator.currentState() == .pausedUser)
            await coordinator.stop()
            _ = try await run.value
        }
        #expect(await sink.clicks == 1)
    }

    @Test func returnInTheOpenedChatStillAsks() async throws {
        let ax = MockAXLayer()
        let sink = OpeningSink(ax, opens: FrontmostWindowInfo(pid: 3, bundleId: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "Chat"))
        let enter = DriveActionProposal(action: DriveAction(kind: .hotkey, keys: ["return"]), intent: "Next")
        let asked = Log(initialState: [])
        let coordinator = follower(HookPlanner([click(), enter]), ax: ax, sink: sink, handback: makeHandback())
        _ = try await coordinator.executeGoal("Tidy up") { _ in asked.withLock { $0.append("asked") }; return .deny }
        #expect(await sink.keys == 0 && asked.withLock { $0.count } == 1)
    }

    @Test func theUsersSwitchResumesWhenTheyGoBack() async throws {
        let ax = MockAXLayer()
        let sink = MockEventSink()
        let planner = HookPlanner([click()]) { call in if call == 0 { await ax.setFront(otherApp) } }
        let coordinator = follower(planner, ax: ax, sink: sink, handback: makeHandback())
        let run = Task { try await coordinator.executeGoal("Tidy up") { _ in .deny } }
        try await Task.sleep(for: .milliseconds(500))
        #expect(await coordinator.currentState() == .pausedUser)
        #expect(await planner.goals.count == 1)
        #expect(await sink.actions.allSatisfy { $0 == "release_all" })
        await ax.setFront(notesApp)
        #expect(try await run.value.state == .succeeded)
        #expect(await planner.goals.count == 3)
    }

    @Test(arguments: [DriveInterruptSignal.userKey, .manualPause, .escape, .secureInput])
    func amendEndsAPauseUnlessItIsHeld(signal: DriveInterruptSignal) async throws {
        let ax = MockAXLayer()
        let sink = MockEventSink()
        let handback = makeHandback()
        let planner = HookPlanner([click()]) { call in
            guard call == 0 else { return }
            await ax.setFront(otherApp)
            handback.triggerPause(signal)
        }
        let coordinator = follower(planner, ax: ax, sink: sink, handback: handback)
        let run = Task { try await coordinator.executeGoal("Tidy up") { _ in .deny } }
        try await Task.sleep(for: .milliseconds(300))
        await coordinator.amend(goal: "do it in this one")
        if signal == .userKey || signal == .manualPause {
            #expect(try await run.value.state == .succeeded)
            #expect(await planner.observations.last?.frontmostBundleId == "com.example.other")
            #expect(await sink.actions.filter { $0.hasPrefix("click") }.count == 1)
        } else {
            try await Task.sleep(for: .milliseconds(400))
            #expect(await coordinator.currentState() == .pausedUser)
            #expect(await sink.actions.allSatisfy { $0 == "release_all" })
            await coordinator.stop()
            _ = try await run.value
        }
    }

    @Test func stopWhileLookingEndsTheRunMeantForIt() async throws {
        let holder = OSAllocatedUnfairLock<DriveCoordinator?>(initialState: nil)
        let planner = HookPlanner([click()])
        let sink = MockEventSink()
        let coordinator = follower(planner, ax: MockAXLayer(), sink: sink,
                                   vision: AnyVision { _ in await holder.withLock { $0 }?.stop() }, handback: makeHandback())
        holder.withLock { $0 = coordinator }
        await #expect(throws: AppError.self) { try await coordinator.look() }
        #expect(try await coordinator.executeGoal("Tidy up") { _ in .deny }.state == .cancelled)
        #expect(await planner.goals.isEmpty)
    }

    @Test func stopBeforeTheFirstPlanNeverPlans() async throws {
        let holder = OSAllocatedUnfairLock<DriveCoordinator?>(initialState: nil)
        let planner = HookPlanner([click()])
        let coordinator = follower(planner, ax: MockAXLayer(), sink: MockEventSink(),
                                   vision: AnyVision { _ in await holder.withLock { $0 }?.stop() }, handback: makeHandback())
        holder.withLock { $0 = coordinator }
        #expect(try await coordinator.executeGoal("Tidy up") { _ in .deny }.state == .cancelled)
        #expect(await planner.goals.isEmpty)
        // A later run on the same coordinator is not cancelled by that old Stop.
        holder.withLock { $0 = nil }
        #expect(try await coordinator.executeGoal("Tidy up") { _ in .deny }.state == .succeeded)
    }

    @Test func stopWhileSettlingEndsTheRun() async throws {
        let ax = MockAXLayer()
        let sink = OpeningSink(ax)
        let planner = HookPlanner([click(), click()])
        let coordinator = follower(planner, ax: ax, sink: sink, handback: makeHandback(), settleMs: 3_000)
        let run = Task { try await coordinator.executeGoal("Tidy up") { _ in .deny } }
        await until { await sink.clicks == 1 }
        await coordinator.stop()
        #expect(try await run.value.state == .cancelled)
        #expect(await planner.goals.count == 1)
        #expect(await sink.clicks == 1)
    }
}
