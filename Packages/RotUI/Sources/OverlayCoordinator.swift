import AppKit
import RotCore
import Combine
import SwiftUI

/// Per-display transparent, click-through overlay window (one per `NSScreen` by `CGDirectDisplayID`).
public final class OverlayWindow: NSPanel {
    public let displayId: CGDirectDisplayID

    public init(screen: NSScreen, displayId: CGDirectDisplayID) {
        self.displayId = displayId
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = RotWindowLevel.overlayWindow.nsLevel // StatusBar (25): below NotchPanel (102) & DriveHUD (103)!
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = RotWindowLevel.standardCollectionBehavior
        sharingType = .none
        setFrame(screen.frame, display: true)
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

/// Perimeter-only ambient listening/thinking/Drive edge glow window (`level = statusBar - 1`).
public final class AmbientGlowWindow: NSPanel {
    public let displayId: CGDirectDisplayID

    public init(screen: NSScreen, displayId: CGDirectDisplayID) {
        self.displayId = displayId
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = RotWindowLevel.ambientGlow.nsLevel
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = RotWindowLevel.standardCollectionBehavior
        sharingType = .none
        setFrame(screen.frame, display: true)
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

/// Floating Drive active HUD pill stacked strictly above `NotchPanel` (level `popUpMenu + 2`).
public final class DriveHUDPanel: NSPanel {
    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = RotWindowLevel.driveHUD.nsLevel
        ignoresMouseEvents = false // Only sized to the compact pill itself.
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = RotWindowLevel.standardCollectionBehavior
        sharingType = .none
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

public enum AmbientGlowState: Equatable, Sendable {
    case idle
    case listening
    case thinking
    case speaking
    case drive
}

@MainActor
public final class DisplayOverlayState: ObservableObject {
    @Published public var marks: [DrawMark] = []
    @Published public var buddyOrigin: NormalizedPoint = NormalizedPoint.clamped(x: 0.5, y: 0.12)
    @Published public var caption: String = ""
    @Published public var ambientState: AmbientGlowState = .idle
    @Published public var rmsLevel: Double = 0
    @Published public var excludedRectsLocal: [CGRect] = []
    @Published public var driveTargetRect: NormalizedRect?
    @Published public var isFadingOut = false

    public init() {}
}

/// Manages one `OverlayWindow` + `AmbientGlowWindow` per connected display (keyed by `CGDirectDisplayID`),
/// smooth scroll/Space/app fade invalidation, and the top-most `DriveHUDPanel`.
@MainActor
public final class OverlayCoordinator: NSObject {
    private var overlays: [CGDirectDisplayID: OverlayWindow] = [:]
    private var glowWindows: [CGDirectDisplayID: AmbientGlowWindow] = [:]
    private var states: [CGDirectDisplayID: DisplayOverlayState] = [:]
    private var globalExcludedRects: [String: CGRect] = [:]
    private var driveHUDPanel: DriveHUDPanel?
    private let driveHUDState = ObservableDriveHUD()
    private var subscriptions = Set<AnyCancellable>()
    private var lastBuddyTipByDisplay: [CGDirectDisplayID: NormalizedPoint] = [:]

    public var onDrivePauseToggle: (() -> Void)?
    public var onDriveStop: (() -> Void)?

    public override init() {
        super.init()
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncDisplayWindows()
            }
            .store(in: &subscriptions)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.fadeOutAndClearAll()
            }
            .store(in: &subscriptions)
    }

    public func activeDisplayIDs() -> [CGDirectDisplayID] {
        Array(overlays.keys).sorted()
    }

    public func setExclusionRect(_ rect: CGRect?, for key: String) {
        if let rect {
            globalExcludedRects[key] = rect
        } else {
            globalExcludedRects.removeValue(forKey: key)
        }
        pushExcludedRectsToDisplays()
    }

    /// Rot's own panel frames in AppKit global coordinates.
    public var exclusionRects: [CGRect] { Array(globalExcludedRects.values) }

    public func marks(on displayId: CGDirectDisplayID) -> [DrawMark] { states[displayId]?.marks ?? [] }

    public func syncDisplayWindows() {
        let screens = NSScreen.screens
        var aliveIDs = Set<CGDirectDisplayID>()
        for screen in screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            aliveIDs.insert(id)
            if let existing = overlays[id] {
                existing.setFrame(screen.frame, display: true)
            }
            if let existingGlow = glowWindows[id] {
                existingGlow.setFrame(screen.frame, display: true)
            }
        }
        for staleID in Array(overlays.keys) where !aliveIDs.contains(staleID) {
            overlays.removeValue(forKey: staleID)?.orderOut(nil)
            glowWindows.removeValue(forKey: staleID)?.orderOut(nil)
            states.removeValue(forKey: staleID)
        }
        pushExcludedRectsToDisplays()
    }

    public func addMark(_ mark: DrawMark) {
        guard let screen = screen(for: mark.displayId) else { return }
        let state = ensureWindows(for: screen, displayId: mark.displayId)
        state.isFadingOut = false

        if mark.kind == .point {
            state.buddyOrigin = lastBuddyTipByDisplay[mark.displayId] ?? currentCursorNormalized(on: screen)
            lastBuddyTipByDisplay[mark.displayId] = mark.anchor
        }
        if let idx = state.marks.firstIndex(where: { $0.id == mark.id }) {
            state.marks[idx] = mark
        } else {
            if state.marks.count >= 48 { state.marks.removeFirst() }
            state.marks.append(mark)
        }
        overlays[mark.displayId]?.rotOrderFront()
        pushExcludedRectsToDisplays()
    }

    public func replaceMarks(_ marks: [DrawMark], on displayId: CGDirectDisplayID) {
        guard let state = states[displayId] else {
            for mark in marks { addMark(mark) }
            return
        }
        state.isFadingOut = false
        state.marks = marks
        if marks.isEmpty && state.caption.isEmpty && state.driveTargetRect == nil {
            overlays[displayId]?.orderOut(nil)
        }
    }

    public func setCaption(_ text: String, on displayId: CGDirectDisplayID? = nil) {
        let targetID = displayId ?? currentCursorDisplayID()
        guard let targetID, let screen = screen(for: targetID) else { return }
        let state = ensureWindows(for: screen, displayId: targetID)
        state.isFadingOut = false
        state.caption = text
        if !text.isEmpty {
            overlays[targetID]?.rotOrderFront()
        }
    }

    public func setAmbientState(_ ambient: AmbientGlowState, rmsLevel: Double = 0, on displayId: CGDirectDisplayID? = nil) {
        let targetID = displayId ?? currentCursorDisplayID()
        guard let targetID, let screen = screen(for: targetID) else { return }
        let state = ensureWindows(for: screen, displayId: targetID)
        state.ambientState = ambient
        state.rmsLevel = rmsLevel
        if ambient == .idle {
            glowWindows[targetID]?.orderOut(nil)
        } else {
            glowWindows[targetID]?.rotOrderFront()
        }
    }

    /// `showsPanel` is off when the notch is already showing the Pause/Stop controls.
    public func updateDriveHUD(_ hud: DriveHUDState, showsPanel: Bool = true) {
        driveHUDState.hud = hud
        if hud.isActive {
            let targetScreen = hud.displayId.flatMap(screen(for:)) ?? NSScreen.main
            if let targetScreen {
                let id = (targetScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? 0
                let overlayState = ensureWindows(for: targetScreen, displayId: id)
                overlayState.driveTargetRect = hud.targetRect
                overlayState.ambientState = .drive
                glowWindows[id]?.rotOrderFront()
                if hud.targetRect != nil {
                    overlays[id]?.rotOrderFront()
                }
                guard showsPanel else { return }
                let panel = ensureDriveHUDPanel()
                let size = NSSize(width: 460, height: 42)
                let vf = targetScreen.visibleFrame
                let origin = NSPoint(x: (vf.midX - size.width / 2).rounded(), y: (vf.maxY - size.height - 62).rounded())
                panel.setFrame(NSRect(origin: origin, size: size), display: true)
                panel.rotOrderFront()
                setExclusionRect(panel.frame, for: "driveHUD")
            }
        } else {
            driveHUDPanel?.orderOut(nil)
            setExclusionRect(nil, for: "driveHUD")
            for (id, state) in states {
                state.driveTargetRect = nil
                if state.ambientState == .drive {
                    state.ambientState = .idle
                    glowWindows[id]?.orderOut(nil)
                }
            }
        }
    }

    /// Graceful 160 ms fade-out on Space switch, app switch, or scroll invalidation.
    public func fadeOutAndClearAll() {
        for state in states.values {
            state.isFadingOut = true
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard let self else { return }
            for (id, state) in self.states where state.isFadingOut {
                state.marks.removeAll()
                state.caption = ""
                state.isFadingOut = false
                self.overlays[id]?.orderOut(nil)
            }
        }
    }

    public func hideAll() {
        for (id, state) in states {
            state.marks.removeAll()
            state.caption = ""
            state.ambientState = .idle
            state.driveTargetRect = nil
            overlays[id]?.orderOut(nil)
            glowWindows[id]?.orderOut(nil)
        }
        driveHUDPanel?.orderOut(nil)
        setExclusionRect(nil, for: "driveHUD")
    }

    private func ensureWindows(for screen: NSScreen, displayId: CGDirectDisplayID) -> DisplayOverlayState {
        if let state = states[displayId] {
            overlays[displayId]?.setFrame(screen.frame, display: true)
            glowWindows[displayId]?.setFrame(screen.frame, display: true)
            return state
        }
        let state = DisplayOverlayState()
        states[displayId] = state

        let overlay = OverlayWindow(screen: screen, displayId: displayId)
        overlay.contentView = NSHostingView(rootView: OverlayCanvasView(state: state))
        overlays[displayId] = overlay

        let glow = AmbientGlowWindow(screen: screen, displayId: displayId)
        glow.contentView = NSHostingView(rootView: AmbientGlowView(state: state))
        glowWindows[displayId] = glow
        return state
    }

    private func ensureDriveHUDPanel() -> DriveHUDPanel {
        if let existing = driveHUDPanel { return existing }
        let panel = DriveHUDPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 42))
        panel.contentView = NSHostingView(rootView: DriveHUDView(
            holder: driveHUDState,
            onPauseToggle: { [weak self] in self?.onDrivePauseToggle?() },
            onStop: { [weak self] in self?.onDriveStop?() }
        ))
        driveHUDPanel = panel
        return panel
    }

    private func pushExcludedRectsToDisplays() {
        for (id, state) in states {
            guard let screen = screen(for: id) else { continue }
            let frame = screen.frame
            state.excludedRectsLocal = globalExcludedRects.values.compactMap { rect in
                let inter = rect.intersection(frame)
                guard !inter.isNull, !inter.isEmpty else { return nil }
                // Convert AppKit global (bottom-left) to SwiftUI top-left local coords.
                return CGRect(
                    x: inter.minX - frame.minX,
                    y: frame.maxY - inter.maxY,
                    width: inter.width,
                    height: inter.height
                )
            }
        }
    }

    private func screen(for displayId: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayId
        }
    }

    private func currentCursorDisplayID() -> CGDirectDisplayID? {
        let loc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(loc) }) ?? NSScreen.main
        return screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private func currentCursorNormalized(on screen: NSScreen) -> NormalizedPoint {
        let p = NSEvent.mouseLocation
        let f = screen.frame
        return NormalizedPoint.clamped(x: (p.x - f.minX) / f.width, y: (f.maxY - p.y) / f.height)
    }
}

/// Renders Bézier Buddy Cursor, spotlight cutout, glowing curved arrows, Catmull-Rom ink,
/// collision-free callout badges with pin-dot leader lines, and unified caption pill.
struct OverlayCanvasView: View {
    @ObservedObject var state: DisplayOverlayState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let bounds = CGRect(origin: .zero, size: size)
            let calloutInputs = buildCalloutInputs(in: size)
            let placed = CalloutLayoutEngine.solve(
                callouts: calloutInputs,
                bounds: bounds,
                // Names keep off the arrows too.
                excludedRects: state.excludedRectsLocal + state.marks.filter { $0.kind == .arrow }.flatMap { shaftRects($0, in: size) }
            )
            let markRects = state.marks.map { markBounds($0, in: size) }
            let captionTop = CalloutLayoutEngine.shouldPlaceCaptionAtTop(
                markRects: markRects,
                in: size,
                excludedRects: state.excludedRectsLocal
            )

            ZStack(alignment: .topLeading) {
                // Soft spotlight dim with feathered even-odd cutout (never blacks out the desktop).
                let spotlights = state.marks.filter { $0.kind == .spotlight }
                if !spotlights.isEmpty {
                    SpotlightOverlayLayer(spotlights: spotlights, size: size)
                        .transition(.opacity)
                }

                // Drive pre-action amber target ring.
                if let target = state.driveTargetRect {
                    let r = rect(for: target, in: size)
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(RotColors.statusDrive, style: StrokeStyle(lineWidth: 2.5, dash: [6, 4]))
                        .frame(width: max(20, r.width + 8), height: max(20, r.height + 8))
                        .position(x: r.midX, y: r.midY)
                        .shadow(color: RotColors.statusDrive.opacity(0.55), radius: 10)
                }

                ForEach(state.marks) { mark in
                    MarkGraphicView(mark: mark, origin: state.buddyOrigin, size: size)
                }

                // Leader lines & collision-free callout badges.
                ForEach(placed) { item in
                    if let mark = state.marks.first(where: { $0.id == item.id }), let label = mark.label, !label.isEmpty {
                        if item.needsLeader {
                            // A leader stops at the edge of what was ringed, not its middle.
                            let end = mark.rect.map { rect(for: $0, in: size).insetBy(dx: -6, dy: -6) }.map {
                                CGPoint(x: min(max(item.leaderStart.x, $0.minX), $0.maxX), y: min(max(item.leaderStart.y, $0.minY), $0.maxY))
                            } ?? item.anchorPoint
                            LeaderLineShape(from: item.leaderStart, to: end)
                                .stroke(.white, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                            LeaderLineShape(from: item.leaderStart, to: end)
                                .stroke(RotColors.calloutAccent(for: mark.colorToken), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            Circle()
                                .fill(RotColors.calloutAccent(for: mark.colorToken))
                                .frame(width: 8, height: 8)
                                .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                                .position(end)
                        }
                        CalloutBadgeView(label: label)
                            .frame(width: item.frame.width, height: item.frame.height)
                            .position(x: item.frame.midX, y: item.frame.midY)
                    }
                }

                if !state.caption.isEmpty {
                    Text(verbatim: state.caption)
                        .font(RotType.captionOverlay)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 11)
                        .background(.black, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .shadow(color: .black.opacity(0.22), radius: 12, y: 6)
                        .frame(maxWidth: min(620, size.width * 0.8))
                        .padding(captionTop ? .top : .bottom, captionTop ? 74 : 28)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: captionTop ? .top : .bottom)
                        .transition(.opacity)
                }
            }
            .opacity(state.isFadingOut ? 0 : 1)
            .animation(reduceMotion ? .easeOut(duration: 0.1) : RotMotion.exit, value: state.isFadingOut)
        }
        .allowsHitTesting(false)
    }

    private func rect(for norm: NormalizedRect, in size: CGSize) -> CGRect {
        CGRect(x: norm.x * size.width, y: norm.y * size.height, width: norm.width * size.width, height: norm.height * size.height)
    }

    private func point(for norm: NormalizedPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: norm.x * size.width, y: norm.y * size.height)
    }

    private func markBounds(_ mark: DrawMark, in size: CGSize) -> CGRect {
        if let r = mark.rect { return rect(for: r, in: size) }
        let p = point(for: mark.end ?? mark.anchor, in: size)
        return CGRect(x: p.x - 16, y: p.y - 16, width: 32, height: 32)
    }

    private func shaftRects(_ mark: DrawMark, in size: CGSize) -> [CGRect] {
        let start = point(for: mark.anchor, in: size), tip = point(for: mark.end ?? mark.anchor, in: size)
        let control = SmartArrowPath.control(from: start, to: tip)
        return (1...8).map {
            let p = BuddyPathMath.evaluate(from: start, control: control, to: tip, t: Double($0) / 8).position
            return CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)
        }
    }

    private func buildCalloutInputs(in size: CGSize) -> [CalloutInput] {
        state.marks.compactMap { mark in
            guard let label = mark.label, !label.isEmpty else { return nil }
            let width = min(240, max(76, CGFloat(label.count) * 7.6 + 28))
            let height: CGFloat = label.count > 34 ? 48 : 30
            // An arrow is named at its tail, clear of its head.
            let anchor = point(for: mark.kind == .arrow ? mark.anchor : mark.end ?? mark.anchor, in: size)
            return CalloutInput(
                id: mark.id,
                targetPoint: anchor,
                targetRect: mark.kind == .arrow ? CGRect(x: anchor.x - 16, y: anchor.y - 16, width: 32, height: 32) : markBounds(mark, in: size),
                size: CGSize(width: width, height: height)
            )
        }
    }
}

private struct SpotlightOverlayLayer: View {
    let spotlights: [DrawMark]
    let size: CGSize

    var body: some View {
        Canvas { ctx, canvasSize in
            var path = Path(CGRect(origin: .zero, size: canvasSize))
            for mark in spotlights {
                let r: CGRect
                if let norm = mark.rect {
                    r = CGRect(x: norm.x * size.width, y: norm.y * size.height, width: norm.width * size.width, height: norm.height * size.height)
                } else {
                    let p = CGPoint(x: mark.anchor.x * size.width, y: mark.anchor.y * size.height)
                    r = CGRect(x: p.x - 60, y: p.y - 36, width: 120, height: 72)
                }
                path.addRoundedRect(in: r.insetBy(dx: -8, dy: -8), cornerSize: CGSize(width: 12, height: 12))
            }
            ctx.fill(path, with: .color(.black.opacity(0.22)), style: FillStyle(eoFill: true))
        }
    }
}

private struct MarkGraphicView: View {
    let mark: DrawMark
    let origin: NormalizedPoint
    let size: CGSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress: CGFloat = 0
    @State private var ripple: CGFloat = 0

    var body: some View {
        let accent = RotColors.calloutAccent(for: mark.colorToken)
        let bounds = CGRect(origin: .zero, size: size)
        Group {
            switch mark.kind {
            case .point:
                let start = CGPoint(x: origin.x * size.width, y: origin.y * size.height)
                let tip = CGPoint(x: mark.anchor.x * size.width, y: mark.anchor.y * size.height)
                let ctrl = BuddyPathMath.controlPoint(from: start, to: tip, avoidingCenter: CGPoint(x: size.width / 2, y: 0), bounds: bounds)
                let sample = BuddyPathMath.evaluate(from: start, control: ctrl, to: tip, t: Double(reduceMotion ? 1 : progress))
                let approach = BuddyPathMath.approachAngle(forTip: tip, in: bounds)
                ZStack {
                    if !reduceMotion {
                        Circle()
                            .stroke(accent.opacity(Double(max(0, 1 - ripple)) * 0.65), lineWidth: 2)
                            .frame(width: 12 + ripple * 44, height: 12 + ripple * 44)
                            .position(tip)
                    }
                    LivePointer(color: accent)
                        .rotationEffect(.radians(approach - .pi * 0.25), anchor: .topLeading)
                        .offset(x: sample.position.x, y: sample.position.y)
                        .frame(width: size.width, height: size.height, alignment: .topLeading)
                }
            case .arrow:
                let start = CGPoint(x: mark.anchor.x * size.width, y: mark.anchor.y * size.height)
                let tip = mark.end.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) } ?? start
                ZStack {
                    InkStroke(path: SmartArrowPath.shaft(from: start, to: tip), color: accent, progress: reduceMotion ? 1 : progress)
                    InkStroke(path: SmartArrowPath.head(from: start, to: tip), color: accent, progress: 1)
                        .opacity(reduceMotion ? 1 : Double(max(0, (progress - 0.72) / 0.28)))
                }
            case .circle, .box, .highlight, .spotlight:
                if let norm = mark.rect {
                    let r = CGRect(x: norm.x * size.width, y: norm.y * size.height, width: norm.width * size.width, height: norm.height * size.height)
                    switch mark.kind {
                    case .highlight:
                        Path(roundedRect: r, cornerRadius: 6).fill(accent.opacity(0.22))
                    case .spotlight:
                        InkStroke(path: Path(roundedRect: r.insetBy(dx: -8, dy: -8), cornerRadius: 12), color: .white, progress: reduceMotion ? 1 : progress)
                    case .circle:
                        InkStroke(path: InkPath.ring(r), color: accent, progress: reduceMotion ? 1 : progress)
                    default:
                        InkStroke(path: Path(roundedRect: r.insetBy(dx: -3, dy: -3), cornerRadius: 11, style: .continuous), color: accent, progress: reduceMotion ? 1 : progress)
                    }
                }
            case .stroke:
                let pts = (mark.points ?? []).prefix(256).map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
                InkStroke(path: smoothedPath(pts), color: accent, progress: reduceMotion ? 1 : progress)
            case .callout:
                EmptyView()
            }
        }
        .onAppear {
            if reduceMotion {
                progress = 1
                ripple = 1
            } else {
                withAnimation(mark.kind == .point ? RotMotion.glide(reduceMotion: false) : RotMotion.draw(reduceMotion: false)) {
                    progress = 1
                }
                withAnimation(.easeOut(duration: 0.65).delay(0.26)) {
                    ripple = 1
                }
            }
        }
    }

    private func smoothedPath(_ pts: [CGPoint]) -> Path {
        guard let first = pts.first else { return Path() }
        var path = Path()
        path.move(to: first)
        for seg in CatmullRomSmoothing.segments(for: pts) {
            path.addCurve(to: seg.end, control1: seg.c1, control2: seg.c2)
        }
        return path
    }
}

/// Custom tapered vector arrow whose exact tip vertex sits strictly at `(0, 0)`.
struct BuddyCursorShape: Shape {
    func path(in rect: CGRect) -> Path {
        let verts = BuddyPathMath.cursorTipRelativeVertices(scale: min(rect.width, rect.height) / 26.0)
        var path = Path()
        path.move(to: verts[0])
        for v in verts.dropFirst() { path.addLine(to: v) }
        path.closeSubpath()
        return path
    }
}

private enum SmartArrowPath {
    static func control(from start: CGPoint, to tip: CGPoint) -> CGPoint {
        let dx = tip.x - start.x
        let dy = tip.y - start.y
        let d = hypot(dx, dy)
        guard d > 1 else { return start }
        let bend = min(0.2, 65 / d)
        return CGPoint(x: start.x + dx / 2 + dy * bend, y: start.y + dy / 2 - dx * bend)
    }

    static func shaft(from start: CGPoint, to tip: CGPoint) -> Path {
        var p = Path()
        p.move(to: start)
        p.addQuadCurve(to: tip, control: control(from: start, to: tip))
        return p
    }

    /// An open chevron, as a hand would draw it.
    static func head(from start: CGPoint, to tip: CGPoint) -> Path {
        let ctrl = control(from: start, to: tip)
        let angle = atan2(tip.y - ctrl.y, tip.x - ctrl.x)
        let len: CGFloat = 16
        var p = Path()
        p.move(to: CGPoint(x: tip.x - len * cos(angle - 0.55), y: tip.y - len * sin(angle - 0.55)))
        p.addLine(to: tip)
        p.addLine(to: CGPoint(x: tip.x - len * cos(angle + 0.55), y: tip.y - len * sin(angle + 0.55)))
        return p
    }
}

private enum InkPath {
    /// A loop drawn in one go: slightly uneven, its end passing just outside its start.
    static func ring(_ rect: CGRect) -> Path {
        let rx = rect.width / 2 + 5, ry = rect.height / 2 + 5
        var path = Path()
        path.addLines((0...96).map { i -> CGPoint in
            let t = Double(i) / 96
            let a = -2.3 + t * (2 * .pi + 0.42)
            let wobble = 1 + 0.018 * sin(2 * a + 0.7) + 0.11 * (t - 0.55)
            return CGPoint(x: rect.midX + rx * wobble * cos(a), y: rect.midY + ry * wobble * sin(a))
        })
        return path
    }
}

/// One confident blue line over a white halo, so it reads on anything.
private struct InkStroke: View {
    let path: Path
    let color: Color
    let progress: CGFloat

    var body: some View {
        let drawn = path.trimmedPath(from: 0, to: progress)
        ZStack {
            drawn.stroke(.white, style: StrokeStyle(lineWidth: 7.5, lineCap: .round, lineJoin: .round))
                .shadow(color: .black.opacity(0.22), radius: 4, y: 1.5)
            drawn.stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        }
    }
}

private struct LeaderLineShape: Shape {
    let from: CGPoint
    let to: CGPoint
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: from)
        p.addLine(to: to)
        return p
    }
}

private struct CalloutBadgeView: View {
    let label: String

    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(.white.opacity(0.2), lineWidth: 1))
            .shadow(color: .black.opacity(0.24), radius: 6, y: 3)
    }
}

/// Perimeter-only Apple Intelligence-style edge glow. Pauses timeline completely when idle (0% GPU).
struct AmbientGlowView: View {
    @ObservedObject var state: DisplayOverlayState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let active = state.ambientState != .idle
        TimelineView(.animation(paused: !active || reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let deg = reduceMotion ? 0 : (t * 48).truncatingRemainder(dividingBy: 360)
            let palette = colors(for: state.ambientState)
            let lineWidth: CGFloat = state.ambientState == .drive ? 5 : (6 + CGFloat(min(1, state.rmsLevel)) * 4)

            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    AngularGradient(colors: palette, center: .center, angle: .degrees(deg)),
                    lineWidth: lineWidth
                )
                .blur(radius: state.ambientState == .drive ? 5 : 10)
                .opacity(active ? 0.68 : 0)
                .ignoresSafeArea()
        }
        .allowsHitTesting(false)
    }

    private func colors(for mode: AmbientGlowState) -> [Color] {
        switch mode {
        case .listening: [RotColors.irisViolet, RotColors.statusListening, RotColors.irisCyan, RotColors.irisViolet]
        case .thinking, .speaking: [RotColors.irisViolet, RotColors.irisCyan, RotColors.accentPrimary, RotColors.irisViolet]
        case .drive: [RotColors.statusDrive, RotColors.statusConfirm, RotColors.statusDrive]
        case .idle: [.clear, .clear]
        }
    }
}

@MainActor
private final class ObservableDriveHUD: ObservableObject {
    @Published var hud = DriveHUDState()
}

private struct DriveHUDView: View {
    @ObservedObject var holder: ObservableDriveHUD
    let onPauseToggle: () -> Void
    let onStop: () -> Void

    var body: some View {
        let hud = holder.hud
        HStack(spacing: 10) {
            Circle()
                .fill(hud.isPaused ? RotColors.statusConfirm : RotColors.statusDrive)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: hud.appName.isEmpty ? "Driving" : "Driving \(hud.appName)")
                    .font(RotType.badgeLabel)
                    .foregroundStyle(RotColors.inkPrimary)
                if !hud.currentActionLabel.isEmpty {
                    Text(verbatim: hud.totalSteps > 0 ? "Step \(hud.stepIndex)/\(hud.totalSteps) · \(hud.currentActionLabel)" : hud.currentActionLabel)
                        .font(RotType.chip)
                        .foregroundStyle(RotColors.inkSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button(hud.isPaused ? "Resume" : "Pause", action: onPauseToggle)
                .buttonStyle(.bordered)
                .controlSize(.mini)
            Button(action: onStop) {
                HStack(spacing: 3) {
                    Text("Stop")
                    KeycapBadge("Esc")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(RotColors.statusDrive)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .rotSurface(.pill, cornerRadius: 21, elevation: 14)
        .overlay(Capsule().strokeBorder(RotColors.statusDrive.opacity(0.45), lineWidth: 1))
    }
}
