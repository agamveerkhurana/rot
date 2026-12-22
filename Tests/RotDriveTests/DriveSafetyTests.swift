import CoreGraphics
import Foundation
import os
import Testing
import RotCore
@testable import RotDrive

/// What a run may do on its own, and what must happen when macOS or the screen says no.
@Suite("Control safety", .timeLimit(.minutes(1)))
struct DriveSafetyTests {
    private static let area = NormalizedRect(x: 0.2, y: 0.3, width: 0.1, height: 0.05)!
    private static func control(_ title: String, role: String = "AXButton") -> AXElementSnapshot {
        AXElementSnapshot(ref: "@e1", role: role, title: title, label: title, rect: area, displayId: 1)
    }
    private static func click(_ intent: String = "Click it") -> DriveActionProposal {
        DriveActionProposal(action: DriveAction(kind: .click, point: area.center), intent: intent)
    }

    private struct Run {
        let summary: DriveRunSummary
        let actions: [String]
        let asked: Int
        let timeline: [DriveTimelineEntry]
    }

    private func run(_ steps: [DriveActionProposal], goal: String = "Tidy up", ax: MockAXLayer, vision: any VisionServicing = MockVisionService(),
                     apps: any AppActionProviding = MockAppLayer(), answer: @escaping @Sendable () async -> ConsentDecision = { .deny }) async throws -> Run {
        let sink = MockEventSink()
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let coordinator = DriveCoordinator(
            planner: ScriptedPlanner(steps), vision: vision, eventSink: sink, appLayer: apps, axLayer: ax,
            handback: HandbackController(sessionTag: sink.sessionTag, interceptor: MockInputInterceptor()),
            config: DriveConfiguration(maxSteps: 3, enableCursorGlide: false, enablePreviewMode: false, pauseIdleTimeoutSeconds: 0.05)
        )
        let summary = try await coordinator.executeGoal(goal) { _ in
            asked.withLock { $0 += 1 }
            return await answer()
        }
        return Run(summary: summary, actions: await sink.actions.filter { $0 != "release_all" },
                   asked: asked.withLock { $0 }, timeline: await coordinator.currentTimeline())
    }

    @Test(arguments: [AppErrorCode.driveBlocked, .groundingFailed]) func aRefusedPressIsNotTurnedIntoAClick(code: AppErrorCode) async throws {
        let ax = MockAXLayer(elements: [Self.control("Export")])
        await ax.setPressResult(.failure(AppError(code: code, userMessage: "No.")))
        let press = DriveActionProposal(action: DriveAction(kind: .axPress), intent: "Press Export", targetRef: "@e1")
        let run = try await run([press], ax: ax)
        #expect(run.actions.isEmpty)
        #expect(run.timeline.first?.status == .error)
        #expect(run.summary.message.contains("did not work"))
    }

    @Test func aRefusedFieldIsNotTypedIntoWhateverHasTheKeyboard() async throws {
        let ax = MockAXLayer(elements: [Self.control("Name", role: "AXTextField")])
        await ax.refuseValues()
        let fill = DriveActionProposal(action: DriveAction(kind: .axSetValue, text: "Sam"), intent: "Fill in the name", targetRef: "@e1")
        #expect(try await run([fill], ax: ax).actions.isEmpty)
    }

    @Test func aCoveredPointIsNotClicked() async throws {
        let ax = MockAXLayer()
        await ax.refuseClicks(AppError(code: .driveBlocked, userMessage: "Covered."))
        let run = try await run([Self.click()], ax: ax)
        #expect(run.actions.isEmpty && run.timeline.first?.message == "Covered.")
    }

    @Test func aControlThatWasNeverListedIsNotGuessed() async throws {
        let ax = MockAXLayer(elements: [Self.control("Export")])
        let run = try await run([DriveActionProposal(action: DriveAction(kind: .axPress), intent: "Press", targetRef: "@e9")], ax: ax)
        #expect(await ax.pressed.isEmpty && run.actions.isEmpty)
        #expect(run.timeline.first?.status == .error)
    }

    /// The model said only "Click it". What is under the point decides.
    @Test func aPointOverASendButtonAsksFirst() async throws {
        let run = try await run([Self.click()], ax: MockAXLayer(elements: [Self.control("Send")]))
        #expect(run.asked == 1 && run.actions.isEmpty && run.summary.state == .cancelled)
    }

    @Test func theModelsOwnWordsCanAskToo() async throws {
        let run = try await run([Self.click("Delete the folder")], ax: MockAXLayer(elements: [Self.control("Continue")]))
        #expect(run.asked == 1 && run.actions.isEmpty)
    }

    @Test func aPointOverAPasswordFieldIsBlocked() async throws {
        let secure = AXElementSnapshot(ref: "@e1", role: "AXTextField", subrole: "AXSecureTextField", rect: Self.area, displayId: 1, isSecure: true)
        let run = try await run([Self.click()], ax: MockAXLayer(elements: [secure]), answer: { .allowOnce })
        #expect(run.asked == 0 && run.actions.isEmpty && run.summary.state == .failed)
    }

    @Test(arguments: [("Open Slackmacgap and read it", 0), ("Tidy up", 1)])
    func onlyAnAppTheUserNamedOpensWithoutAsking(goal: String, expected: Int) async throws {
        let open = DriveActionProposal(action: DriveAction(kind: .openApp, targetAppBundleId: "com.example.slackmacgap"), intent: "Open the app")
        #expect(try await run([open], goal: goal, ax: MockAXLayer()).asked == expected)
    }

    @Test(arguments: [
        ("Find a video on YouTube", "https://www.youtube.com/results?search_query=cats", true),
        ("Open docs.python.org", "https://docs.python.org/3/", true),
        ("Find a video on YouTube", "https://youtube.example.com/?q=secret", false),
        ("Find a video on YouTube", "https://notyoutube.com", false),
        ("Tidy up", "https://example.com/?text=private", false)
    ]) func onlyASiteTheUserNamedOpensWithoutAsking(goal: String, address: String, named: Bool) {
        #expect(DriveNames.goal(goal, namesSite: address) == named)
    }

    @Test func approvalDoesNotCoverAWindowThatChangedMeanwhile() async throws {
        let ax = MockAXLayer(elements: [Self.control("Send")])
        let run = try await run([Self.click()], ax: ax, answer: {
            await ax.setFront(FrontmostWindowInfo(pid: 999, bundleId: "com.apple.Notes", appName: "Notes", windowTitle: "Another note"))
            return .allowOnce
        })
        #expect(run.asked == 1 && run.actions.isEmpty)
    }

    @Test func aStepThatCannotBeCheckedIsNotCalledDone() async throws {
        let run = try await run([Self.click()], ax: MockAXLayer(), vision: OneLook())
        #expect(run.actions.count == 1 && run.summary.state == .failed)
        #expect(run.timeline.first?.verified == false)
    }

    @Test(arguments: [
        ("com.apple.Terminal", DriveAction(kind: .typeText, text: "ls"), true),
        ("com.apple.Terminal", DriveAction(kind: .hotkey, keys: ["Return"]), true),
        ("com.tinyspeck.slackmacgap", DriveAction(kind: .hotkey, keys: ["enter"]), true),
        ("com.tinyspeck.slackmacgap", DriveAction(kind: .typeText, text: "hello"), false),
        ("com.apple.TextEdit", DriveAction(kind: .hotkey, keys: ["return"]), false)
    ]) func returnAsksWhereItRunsOrSends(app: String, action: DriveAction, asks: Bool) {
        let seen = DriveObservation(stepIndex: 0, frontmostBundleId: app, displayId: 1, displayBoundsCG: CGRect(x: 0, y: 0, width: 100, height: 100))
        let result = DriveRiskGate().evaluate(proposal: DriveActionProposal(action: action, intent: "Next"), observation: seen, config: DriveConfiguration())
        #expect(result.requiresConfirmation == asks)
    }

    @Test(arguments: [
        ("com.google.Chrome", "Instagram • Direct", "AXTextArea", "Message", true),
        ("com.google.Chrome", "Instagram", nil, "", true),
        ("com.apple.Safari", "Some forum", "AXTextArea", "", true),
        ("com.google.Chrome", "Google", "AXTextArea", "Search", false),
        ("com.google.Chrome", "New Tab", "AXTextField", "Address and search bar", false),
        ("com.google.Chrome", "Budget - Google Docs", "AXTextArea", "Document content", false),
        ("com.apple.TextEdit", "Untitled", "AXTextArea", "", false),
        ("com.example.unknown", "Chatter", "AXTextField", "Write a message", true)
    ] as [(String, String, String?, String, Bool)]) func returnInAChatOnAPageAsks(app: String, page: String, role: String?, label: String, asks: Bool) {
        let focus = role.map { [AXElementSnapshot(ref: "@e1", role: $0, label: label, rect: .clamped(x: 0, y: 0, width: 0.1, height: 0.1), displayId: 1, focused: true)] }
        let seen = DriveObservation(stepIndex: 0, frontmostBundleId: app, windowTitle: page, displayId: 1,
                                    displayBoundsCG: CGRect(x: 0, y: 0, width: 100, height: 100), axElements: focus ?? [])
        for action in [DriveAction(kind: .hotkey, keys: ["Return"]), DriveAction(kind: .typeText, text: "hello\n")] {
            let result = DriveRiskGate().evaluate(proposal: DriveActionProposal(action: action, intent: "Next"), observation: seen, config: DriveConfiguration())
            #expect(result.requiresConfirmation == asks, "\(page) \(action.kind)")
        }
        let typing = DriveRiskGate().evaluate(proposal: DriveActionProposal(action: DriveAction(kind: .typeText, text: "hello"), intent: "Next"), observation: seen, config: DriveConfiguration())
        #expect(!typing.requiresConfirmation)
    }
}

/// Sees the screen once, then never again.
private actor OneLook: VisionServicing {
    private var looks = 0
    func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode) async throws -> CapturedFrame {
        looks += 1
        guard looks == 1 else { throw AppError(code: .captureFailed, userMessage: "Blocked.") }
        return try await MockVisionService().capture(displayId: displayId, mode: mode)
    }
    func ground(target: String, in frame: CapturedFrame) async throws -> [GroundCandidate] { [] }
}
