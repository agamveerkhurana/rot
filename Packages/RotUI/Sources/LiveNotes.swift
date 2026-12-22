import AppKit
import RotCore
import SwiftUI

/// Finds each note a place near what it describes, covering nothing else. Top-left coordinates.
enum LiveNotePlacement {
    static func place(size: CGSize, anchor: CGPoint?, occupied: [CGRect], bounds: CGRect) -> CGPoint {
        let safe = bounds.insetBy(dx: 16, dy: 16)
        let target = anchor ?? CGPoint(x: safe.maxX - size.width / 2, y: safe.minY + safe.height * 0.22)
        func clamp(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(max(p.x, safe.minX), max(safe.minX, safe.maxX - size.width)),
                    y: min(max(p.y, safe.minY), max(safe.minY, safe.maxY - size.height)))
        }
        func overlap(_ p: CGPoint) -> CGFloat {
            let rect = CGRect(origin: p, size: size).insetBy(dx: -6, dy: -6)
            var taken = occupied
            if let anchor { taken.append(CGRect(x: anchor.x - 8, y: anchor.y - 8, width: 16, height: 16)) }
            return taken.reduce(0) {
                let shared = $1.intersection(rect)
                return $0 + (shared.isNull ? 0 : shared.width * shared.height)
            }
        }
        // Beside the point first: right, left, below, above.
        let gap: CGFloat = 20
        let beside = [
            CGPoint(x: target.x + gap, y: target.y - 24), CGPoint(x: target.x - gap - size.width, y: target.y - 24),
            CGPoint(x: target.x - size.width / 2, y: target.y + gap), CGPoint(x: target.x - size.width / 2, y: target.y - gap - size.height)
        ]
        let preferred = anchor == nil ? [CGPoint(x: safe.maxX - size.width, y: target.y)] : beside
        if let free = preferred.map(clamp).first(where: { overlap($0) == 0 }) { return free }
        var best = clamp(preferred[0]), bestScore = CGFloat.infinity
        for y in stride(from: safe.minY, through: max(safe.minY, safe.maxY - size.height), by: 12) {
            for x in stride(from: safe.minX, through: max(safe.minX, safe.maxX - size.width), by: 12) {
                let p = CGPoint(x: x, y: y)
                let score = overlap(p) * 1000 + hypot(x + size.width / 2 - target.x, y + size.height / 2 - target.y)
                if score < bestScore { (best, bestScore) = (p, score) }
            }
        }
        return best
    }
}

struct LiveNoteView: View {
    let text: String
    var onClose: () -> Void = {}
    var onDrag: () -> Void = {}
    var onDrop: () -> Void = {}
    @State var hovering = false
    @Environment(\.liveStill) private var still

    /// Room around the card for the close button that sits on its corner.
    static let inset: CGFloat = 9

    var body: some View {
        Text(verbatim: String(text.prefix(600)))
            .font(.system(size: 17))
            .lineSpacing(1.5)
            .foregroundStyle(LiveMetrics.ink)
            .lineLimit(14)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 320 - 32, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            // On screen the window casts the shadow, so clicks pass everywhere around the card.
            .liveCard(radius: 14, shadow: still)
            .gesture(DragGesture(minimumDistance: 1).onChanged { _ in onDrag() }.onEnded { _ in onDrop() })
            .padding(Self.inset)
            .overlay(alignment: .topLeading) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Color.black.opacity(0.82), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1))
                        .contentShape(Circle())
                }
                .buttonStyle(LivePress())
                .opacity(hovering ? 1 : 0)
                .accessibilityLabel("Remove note")
            }
            .onHover { hovering = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Remove note", onClose)
    }
}

@MainActor
final class LiveNoteBoard {
    private var panels: [String: NSPanel] = [:]
    private var drags: [String: (mouse: NSPoint, origin: NSPoint)] = [:]
    var onChange: (() -> Void)?
    var sharingType: NSWindow.SharingType = .none { didSet { panels.values.forEach { $0.sharingType = sharingType } } }
    var frames: [CGRect] { panels.values.map { $0.frame.insetBy(dx: LiveNoteView.inset, dy: LiveNoteView.inset) } }

    func add(id: String, text: String, at point: NormalizedPoint?, on screen: NSScreen, avoiding: [CGRect]) {
        let old = panels.removeValue(forKey: id)
        let host = LiveHostingView(rootView: LiveNoteView(
            text: text, onClose: { [weak self] in self?.remove(id) },
            onDrag: { [weak self] in self?.drag(id) }, onDrop: { [weak self] in self?.drags[id] = nil; self?.onChange?() }
        ))
        let size = host.fittingSize
        let card = CGSize(width: size.width - LiveNoteView.inset * 2, height: size.height - LiveNoteView.inset * 2)
        let area = screen.visibleFrame
        // To top-left coordinates within this screen, and back.
        func local(_ r: CGRect) -> CGRect { CGRect(x: r.minX - screen.frame.minX, y: screen.frame.maxY - r.maxY, width: r.width, height: r.height) }
        let origin = old.map { local($0.frame.insetBy(dx: LiveNoteView.inset, dy: LiveNoteView.inset)).origin }
            ?? LiveNotePlacement.place(size: card, anchor: point.map { CGPoint(x: $0.x * screen.frame.width, y: $0.y * screen.frame.height) },
                                       occupied: (frames + avoiding).map(local), bounds: local(area))
        old?.orderOut(nil)
        let frame = CGRect(x: screen.frame.minX + origin.x - LiveNoteView.inset,
                           y: screen.frame.maxY - origin.y - card.height - LiveNoteView.inset, width: size.width, height: size.height)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.configureAsLive(level: .lessonCard)
        panel.hasShadow = true
        panel.sharingType = sharingType
        panel.animationBehavior = .utilityWindow
        panel.contentView = host
        panels[id] = panel
        panel.rotOrderFront()
        panel.invalidateShadow()
        onChange?()
    }

    func remove(_ id: String) {
        panels.removeValue(forKey: id)?.orderOut(nil)
        onChange?()
    }

    func clear() {
        panels.values.forEach { $0.orderOut(nil) }
        panels = [:]
        onChange?()
    }

    private func drag(_ id: String) {
        guard let panel = panels[id] else { return }
        let mouse = NSEvent.mouseLocation
        let start = drags[id] ?? (mouse, panel.frame.origin)
        drags[id] = start
        panel.setFrameOrigin(NSPoint(x: start.origin.x + mouse.x - start.mouse.x, y: start.origin.y + mouse.y - start.mouse.y))
    }
}

// MARK: - Agent cursor

/// Rot's own pointer: a blue arrow with a white rim. Its tip is the view's top-left corner.
struct LivePointer: View {
    var color = LiveMetrics.blue

    var body: some View {
        ZStack(alignment: .topLeading) {
            BuddyCursorShape().stroke(.white, style: StrokeStyle(lineWidth: 4.5, lineJoin: .round))
            BuddyCursorShape().fill(color)
            BuddyCursorShape().stroke(color, style: StrokeStyle(lineWidth: 1, lineJoin: .round))
        }
        .frame(width: 24, height: 24, alignment: .topLeading)
        .compositingGroup()
        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
    }
}

@MainActor
final class LiveCursorState: ObservableObject {
    @Published var presses = 0
    @Published var tagged = true
}

struct LiveCursorView: View {
    @ObservedObject var state: LiveCursorState
    /// Where the pointer's tip sits inside the window.
    static let tip = CGPoint(x: 34, y: 34)

    var body: some View {
        ZStack(alignment: .topLeading) {
            if state.presses > 0 { LiveRipple().id(state.presses).position(Self.tip) }
            LivePointer()
                .offset(x: Self.tip.x, y: Self.tip.y)
            Text("Rot")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(LiveMetrics.blue, in: Capsule())
                .overlay(Capsule().strokeBorder(.white, lineWidth: 1))
                .shadow(color: .black.opacity(0.2), radius: 3, y: 1.5)
                .offset(x: Self.tip.x + 17, y: Self.tip.y + 23)
                .opacity(state.tagged ? 1 : 0)
                .animation(.easeOut(duration: 0.3), value: state.tagged)
        }
        .frame(width: 110, height: 80, alignment: .topLeading)
        .accessibilityHidden(true)
    }
}

private struct LiveRipple: View {
    @State private var out = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .stroke(LiveMetrics.blue, lineWidth: 2.5)
            .background(Circle().fill(LiveMetrics.blue.opacity(0.14)))
            .frame(width: 56, height: 56)
            .scaleEffect(out || reduceMotion ? 1 : 0.15)
            .opacity(out ? 0 : 0.9)
            .onAppear { withAnimation(.easeOut(duration: 0.5)) { out = true } }
    }
}

@MainActor
final class LiveAgentCursor {
    let panel: NSPanel
    private let state = LiveCursorState()
    private var motion: Task<Void, Never>?
    private var fade: Task<Void, Never>?
    private var tip: CGPoint?

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 110, height: 80), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.configureAsLive(level: .driveHUD)
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: LiveCursorView(state: state))
    }

    /// `point` is global with a top-left origin, as events use.
    func move(to point: CGPoint, duration: Double) {
        motion?.cancel()
        let end = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y)
        let start = tip ?? NSEvent.mouseLocation
        if tip == nil {
            state.tagged = true
            fade?.cancel()
            fade = Task { [state] in
                try? await Task.sleep(for: .seconds(1 + max(0, duration)))
                guard !Task.isCancelled else { return }
                state.tagged = false
            }
        }
        set(start)
        panel.rotOrderFront()
        guard duration > 0, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return set(end) }
        let control = BuddyPathMath.controlPoint(from: start, to: end)
        motion = Task { [weak self] in
            let began = ContinuousClock.now
            var t = 0.0
            while t < 1, !Task.isCancelled {
                t = min(1, began.duration(to: .now) / .seconds(duration))
                let eased = t * t * (3 - 2 * t)
                self?.set(BuddyPathMath.evaluate(from: start, control: control, to: end, t: eased).position)
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }

    func press() { state.presses += 1 }

    func hide() {
        motion?.cancel()
        fade?.cancel()
        tip = nil
        state.presses = 0
        panel.orderOut(nil)
    }

    private func set(_ point: CGPoint) {
        tip = point
        panel.setFrameOrigin(NSPoint(x: point.x - LiveCursorView.tip.x, y: point.y - panel.frame.height + LiveCursorView.tip.y))
    }
}
