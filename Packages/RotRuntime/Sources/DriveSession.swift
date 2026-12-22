import AppKit
import RotContext
import RotCore
import RotDrive
import RotUI
import RotVision
import RotVoice
import Foundation
import os

/// Connects the one global input tap to Drive's handback, and ignores the user working Rot's own controls.
final class HandbackBridge: Sendable {
    private struct State {
        var isConfirming = false
        var ownPanels: [CGRect] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    let handback: HandbackController
    /// Turns down the open approval card, so stopping never waits for it to be answered.
    private let refuse: @Sendable () -> Void

    init(handback: HandbackController, refuse: @escaping @Sendable () -> Void) {
        self.handback = handback
        self.refuse = refuse
    }

    func setConfirming(_ on: Bool) {
        state.withLock { $0.isConfirming = on }
    }

    /// Panel frames in the tap's coordinates (top-left origin).
    func setOwnPanels(_ rects: [CGRect]) {
        state.withLock { $0.ownPanels = rects }
    }

    func receive(_ event: DriveInterruptEvent) {
        let current = state.withLock { $0 }
        func onOwnPanel(_ point: CGPoint) -> Bool { current.ownPanels.contains { $0.contains(point) } }
        switch event {
        case .escape:
            handback.triggerPause(.escape)
            if current.isConfirming { refuse() }
        case .emergencyStop:
            handback.triggerAbort(.emergencyChord)
            if current.isConfirming { refuse() }
        case .secureInputEnabled: handback.notifySecureInputChanged(true)
        case .tapDisabled: handback.triggerPause(.tapDisabled)
        // Nothing runs while a confirmation is showing, and answering it needs the mouse or keyboard.
        case .userKey: if !current.isConfirming { handback.triggerPause(.userKey) }
        case .mouseClick(let point):
            if !current.isConfirming, !onOwnPanel(point) { handback.triggerPause(.userClick) }
        case .scroll: if !current.isConfirming { handback.triggerPause(.userScroll) }
        case .mouseNudge(let distance, _):
            if !current.isConfirming { handback.triggerPause(.mouseNudge(distancePt: distance)) }
        }
    }
}

/// Drive looks at the screen under the same rules as a question: never a blocked app or site, and never a guess.
struct ApprovedVision: VisionServicing {
    let vision: any GroundingVision
    let approvedOrigin: @Sendable () async -> AmbientOrigin?

    func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode) async throws -> CapturedFrame {
        guard let origin = await approvedOrigin() else {
            throw AppError(code: .privacyBlocked, userMessage: "The app or page in front is blocked, or could not be identified.")
        }
        let frame = try await vision.capture(displayId: displayId, mode: mode, origin: origin)
        guard frame.envelope.bundleId == origin.bundleId, await vision.isCurrent(frame.envelope, origin: origin),
              await approvedOrigin()?.isSamePlace(as: origin) == true else {
            throw AppError(code: .captureFailed, userMessage: "The window changed while Rot was looking at it.", retryable: true)
        }
        return frame
    }

    func ground(target: String, in frame: CapturedFrame) async throws -> [GroundCandidate] {
        try await vision.ground(target: target, in: frame)
    }
}

/// Forwards Drive progress to the notch and overlay, and keeps the tap's idea of where the pointer should be.
struct DriveReporter: DriveUIReporting {
    let interceptor: InputInterceptor
    let onState: @MainActor @Sendable (JobState, String) -> Void
    var onPreview: @MainActor @Sendable (DriveActionProposal, NormalizedRect?) -> Void = { _, _ in }
    var onEntry: @MainActor @Sendable (DriveTimelineEntry) -> Void = { _ in }
    var onGlide: @MainActor @Sendable (CGPoint, CGDirectDisplayID, Double) -> Void = { _, _, _ in }
    var onPress: @MainActor @Sendable () -> Void = {}

    func onCursorGlide(_ sample: CursorGlideSample) async {
        await interceptor.setDrivePointerOrigin(sample.point)
    }

    func onActionPreview(proposal: DriveActionProposal, targetRect: NormalizedRect?) async {
        await onPreview(proposal, targetRect)
    }

    func onTimelineEntry(_ entry: DriveTimelineEntry) async {
        await onEntry(entry)
    }

    func onRunStateChanged(_ state: JobState, detail: String) async {
        await onState(state, detail)
    }

    func onPointerGlide(to point: CGPoint, displayId: CGDirectDisplayID, durationMs: Int) async {
        await onGlide(point, displayId, Double(durationMs) / 1000)
    }

    func onPointerPress(at point: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, clickCount: Int) async {
        await onPress()
    }
}

/// One stretch of control over the Mac, with the input tap that lets the user take it back.
@MainActor
final class DriveRun {
    let coordinator: DriveCoordinator
    let bridge: HandbackBridge
    private let interceptor: InputInterceptor
    private let sinkTag: Int64
    private let nudge: Double

    init(coordinator: DriveCoordinator, bridge: HandbackBridge, interceptor: InputInterceptor, sinkTag: Int64, nudge: Double) {
        self.coordinator = coordinator
        self.bridge = bridge
        self.interceptor = interceptor
        self.sinkTag = sinkTag
        self.nudge = nudge
    }

    func execute(
        _ goal: String, startingFrom look: DriveObservation? = nil,
        consent: @escaping @Sendable (ConsentRequest) async -> ConsentDecision
    ) async throws -> DriveRunSummary {
        await interceptor.setSyntheticEventTag(sinkTag)
        await interceptor.setDriveNudgeThreshold(nudge)
        await interceptor.setDrivePointerOrigin(CGEvent(source: nil)?.location)
        let id = await interceptor.registerDriveInterruptHandler { [bridge] in bridge.receive($0) }
        let result: Result<DriveRunSummary, any Error>
        do {
            result = .success(try await coordinator.executeGoal(goal, startingFrom: look) { [bridge] request in
                bridge.setConfirming(true)
                defer { bridge.setConfirming(false) }
                return await consent(request)
            })
        } catch { result = .failure(error) }
        await interceptor.unregisterHandler(id: id)
        await interceptor.setDrivePointerOrigin(nil)
        return try result.get()
    }
}

/// What Drive touches on the Mac. Replaced in tests so nothing real is clicked.
public struct DriveHardware: Sendable {
    public var makeSink: @Sendable () -> any EventSink
    public var appLayer: any AppActionProviding
    public var axLayer: any AXActionProviding

    public init(
        makeSink: @escaping @Sendable () -> any EventSink = { CGEventSink() },
        appLayer: any AppActionProviding = SystemAppActionLayer(),
        axLayer: any AXActionProviding = SystemAXActionLayer()
    ) {
        self.makeSink = makeSink
        self.appLayer = appLayer
        self.axLayer = axLayer
    }
}
