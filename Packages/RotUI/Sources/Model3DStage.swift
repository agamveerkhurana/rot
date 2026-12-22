import AppKit
import RotCore
import Metal
import SceneKit
import SwiftUI
import simd

struct Model3DPose: Equatable {
    var azimuth: Float = 0.6
    var elevation: Float = 0.32
    var distance: Float = 20
    var target = SIMD3<Float>.zero

    static func direction(_ azimuth: Float, _ elevation: Float) -> SIMD3<Float> {
        [sin(azimuth) * cos(elevation), sin(elevation), cos(azimuth) * cos(elevation)]
    }

    var direction: SIMD3<Float> { Self.direction(azimuth, elevation) }
    var eye: SIMD3<Float> { target + direction * distance }

    private var tangent: Float { tan(Model3DScene.fieldOfView / 2 * .pi / 180) }

    /// Where a point lands in a panel of this size (top-left origin). Nil behind the camera.
    func project(_ point: SIMD3<Float>, in size: CGSize) -> CGPoint? {
        let z = direction, x = simd_normalize(simd_cross([0, 1, 0], z)), y = simd_cross(z, x)
        let relative = point - eye
        let depth = -simd_dot(relative, z)
        guard depth > 1e-4, size.height > 0 else { return nil }
        let aspect = Float(size.width / size.height)
        let nx = simd_dot(relative, x) / (depth * tangent * aspect), ny = simd_dot(relative, y) / (depth * tangent)
        return CGPoint(x: CGFloat(nx + 1) / 2 * size.width, y: CGFloat(1 - ny) / 2 * size.height)
    }

    /// Fits the points into `stage` (fractions of the panel). `turning` leaves room for the object to revolve.
    static func framing(_ points: [SIMD3<Float>], azimuth: Float, elevation: Float, stage: CGRect, aspect: CGFloat, turning: Bool) -> Model3DPose {
        var pose = Model3DPose(azimuth: azimuth, elevation: elevation)
        guard let first = points.first else { return pose }
        let box = points.reduce((first, first)) { (simd_min($0.0, $1), simd_max($0.1, $1)) }
        let centre = (box.0 + box.1) / 2
        let points = turning ? swept(points, around: centre, from: box.0.y, to: box.1.y) : points
        let z = pose.direction, x = simd_normalize(simd_cross([0, 1, 0], z)), y = simd_cross(z, x)
        let ty = pose.tangent, tx = ty * Float(aspect)
        let sx = max(0.05, tx * Float(stage.width)), sy = max(0.05, ty * Float(stage.height))
        let seen = points.map { point in
            let r = point - centre
            return SIMD3<Float>(simd_dot(r, x), simd_dot(r, y), simd_dot(r, z))
        }
        // Perspective makes near corners loom, so the middle of what is seen is found by trial.
        var middle = SIMD2<Float>.zero
        var distance: Float = 0.001
        for _ in 0..<4 {
            distance = seen.reduce(0.001) { max($0, $1.z + max(abs($1.x - middle.x) / sx, abs($1.y - middle.y) / sy)) }
            var low = SIMD2<Float>(repeating: .infinity), high = -low
            for p in seen {
                let spot = SIMD2(p.x - middle.x, p.y - middle.y) / max(0.001, distance - p.z)
                low = simd_min(low, spot)
                high = simd_max(high, spot)
            }
            middle += (low + high) / 2 * distance
        }
        distance = seen.reduce(0.001) { max($0, $1.z + max(abs($1.x - middle.x) / sx, abs($1.y - middle.y) / sy)) } * 1.04
        let offset = SIMD2(Float(stage.midX - 0.5) * 2, Float(0.5 - stage.midY) * 2)
        pose.distance = distance
        pose.target = centre + x * (middle.x - offset.x * tx * distance) + y * (middle.y - offset.y * ty * distance)
        return pose
    }

    /// The outline a revolving object passes through: a ring at each height, as wide as anything near that height.
    private static func swept(_ points: [SIMD3<Float>], around centre: SIMD3<Float>, from low: Float, to high: Float) -> [SIMD3<Float>] {
        let bands = 8
        var radius = [Float](repeating: -1, count: bands + 1)
        for p in points {
            let band = high > low ? Int(((p.y - low) / (high - low) * Float(bands)).rounded()) : 0
            radius[band] = max(radius[band], simd_length(SIMD2(p.x - centre.x, p.z - centre.z)))
        }
        return radius.enumerated().filter { $0.element >= 0 }.flatMap { band, r in
            (0..<12).map { step in
                let a = Float(step) / 12 * 2 * .pi
                return SIMD3(centre.x + cos(a) * r, low + (high - low) * Float(band) / Float(bands), centre.z + sin(a) * r)
            }
        }
    }
}

private final class Model3DPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class Model3DView: SCNView {
    var onDrag: (CGFloat, CGFloat) -> Void = { _, _ in }
    var onZoom: (CGFloat) -> Void = { _ in }
    var onClick: (CGPoint) -> Void = { _ in }
    var onReset: () -> Void = {}
    private(set) var isDragging = false
    private var travelled: CGFloat = 0

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        isDragging = true
        travelled = 0
    }
    override func mouseDragged(with event: NSEvent) {
        travelled += abs(event.deltaX) + abs(event.deltaY)
        if travelled > 3 { onDrag(event.deltaX, event.deltaY) }
    }
    override func mouseUp(with event: NSEvent) {
        isDragging = false
        guard travelled <= 3 else { return }
        if event.clickCount == 2 { return onReset() }
        let p = convert(event.locationInWindow, from: nil)
        onClick(CGPoint(x: p.x, y: bounds.height - p.y))
    }
    override func scrollWheel(with event: NSEvent) { onZoom(1 - event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.05)) }
    override func magnify(with event: NSEvent) { onZoom(1 - event.magnification) }
}

/// Lets the pointer through to the object wherever there is no control.
private final class Model3DOverlay: NSHostingView<Model3DChromeRoot> {
    var controls: () -> [CGRect] = { [] }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let topLeft = CGPoint(x: local.x, y: isFlipped ? local.y : bounds.height - local.y)
        return controls().contains { $0.contains(topLeft) } ? super.hitTest(point) : nil
    }
}

private final class Model3DTicker: NSObject {
    var tick: @MainActor (Double) -> Void = { _ in }
    private var last: CFTimeInterval?

    @MainActor @objc func step(_ link: CADisplayLink) {
        let delta = last.map { min(0.1, link.timestamp - $0) } ?? 1 / 60
        last = link.timestamp
        tick(delta)
    }
}

/// The 3D object floating on the desktop, built part by part while it is being designed.
@MainActor
public final class ModelStageController {
    public private(set) var isVisible = false
    public private(set) var title = ""
    /// Non-minor, in order of arrival.
    public var partNames: [String] { model.names }
    public private(set) var steps: [ModelStep] = []
    /// Nil shows the whole object.
    public private(set) var currentStep: Int?
    public private(set) var isBuilding = false
    public var sharingType: NSWindow.SharingType = .none { didSet { panel?.sharingType = sharingType } }
    /// The panel in AppKit global coordinates, nil when hidden.
    public var onExclusionRectChanged: ((CGRect?) -> Void)?
    public var onClosed: (() -> Void)?
    /// A tour step has just come up.
    public var onStep: ((ModelStep) -> Void)?

    let model = Model3DScene()
    let chrome = Model3DChromeModel()
    private(set) var pose = Model3DPose()
    private(set) var focusKeys: [String] = []
    var reduceMotionOverride: Bool?
    private var azimuth: Float = 0.6
    private var elevation: Float = 0.32
    private var zoom: Float = 1
    private var touched = false
    /// Seconds the turntable has run. It rests after a while, because every frame costs battery.
    private var turned = 0.0
    static let turnLimit = 60.0
    private(set) var frameRate: Float = 60
    private var userClosed = false
    private var needsSnap = true
    private var message: String?
    private var latest: String?
    private var time = 0.0
    private var size = CGSize(width: 560, height: 520)
    private(set) var panel: NSPanel?
    private var view: Model3DView?
    private var link: CADisplayLink?
    private let ticker = Model3DTicker()
    private var drag: (mouse: NSPoint, origin: NSPoint)?
    private var moved = false
    private var hovering = false
    /// Parts made see-through because they hid what was being looked at.
    private var inTheWay: Set<String> = []
    private var renderer: SCNRenderer?

    public init() {
        chrome.onClose = { [weak self] in self?.userClose() }
        chrome.onBack = { [weak self] in self?.show(.previousStep) }
        chrome.onNext = { [weak self] in
            guard let self, let step = currentStep else { return }
            if step + 1 < steps.count { show(.nextStep) } else { show(.focus([])) }
        }
        chrome.onTour = { [weak self] in self?.show(.step(0)) }
        chrome.onDrag = { [weak self] in self?.dragged() }
        chrome.onDrop = { [weak self] in self?.drag = nil }
        ticker.tick = { [weak self] in self?.tick($0) }
    }

    private var reduceMotion: Bool { reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    // MARK: Building

    public func beginBuilding(_ title: String) {
        userClosed = false
        message = nil
        latest = nil
        isBuilding = true
        turned = 0
        if model.isEmpty {
            self.title = Self.clip(title, Model3DLimits.name)
            resetView()
            needsSnap = true
        } else {
            wholeObject()
        }
        present()
    }

    public func apply(_ command: ModelCommand) {
        switch command {
        case let .start(title):
            model.clear()
            steps = []
            focusKeys = []
            currentStep = nil
            latest = nil
            message = nil
            self.title = Self.clip(title, Model3DLimits.name)
            isBuilding = true
            resetView()
            needsSnap = true
        case let .part(part):
            let wasEmpty = model.isEmpty
            guard model.add(part, at: time) else { return }
            if !part.isMinor { latest = Self.clip(part.name, Model3DLimits.name) }
            if wasEmpty { needsSnap = true }
            emphasise()
        case let .remove(name):
            model.remove(name)
            focusKeys = model.matching(focusKeys)
            emphasise()
        case let .motion(motion):
            model.move(motion)
            emphasise()
        case let .step(step):
            guard steps.count < Model3DLimits.steps else { return }
            steps.append(ModelStep(title: Self.clip(step.title, Model3DLimits.name), text: Self.clip(step.text, Model3DLimits.text),
                                   parts: Array(step.parts.prefix(Model3DLimits.parts)), ghost: Array(step.ghost.prefix(Model3DLimits.parts))))
        case .clearSteps:
            steps = []
            wholeObject()
        case let .problem(text):
            return fail(text)
        case .done:
            return finishBuilding()
        }
        if !isVisible, !userClosed { present() } else { refresh() }
    }

    public func finishBuilding() {
        isBuilding = false
        latest = nil
        refresh()
    }

    public func fail(_ message: String) {
        isBuilding = false
        latest = nil
        self.message = Self.clip(message, 160)
        if !isVisible, !userClosed { present() } else { refresh() }
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.prefix(limit).split(whereSeparator: \.isNewline).joined(separator: " ")
        return text.count > limit ? flat + "…" : flat
    }

    // MARK: Looking

    public func show(_ view: ModelView) {
        if view == .close { return close() }
        if !isVisible {
            guard !model.isEmpty else { return }
            userClosed = false
            present()
        }
        switch view {
        case let .focus(names):
            wholeObject()
            focusKeys = model.matching(names)
            if !focusKeys.isEmpty {
                emphasise()
                turnToFocus()
            }
        case .nextStep:
            go(currentStep.map { $0 + 1 } ?? 0)
        case .previousStep:
            guard let step = currentStep else { return }
            if step > 0 { go(step - 1) } else { wholeObject() }
        case let .step(index):
            go(index)
        case .close:
            break
        }
        refresh()
    }

    private func go(_ index: Int) {
        guard !steps.isEmpty else { return }
        let index = min(steps.count - 1, max(0, index))
        currentStep = index
        inTheWay = []
        focusKeys = model.matching(steps[index].parts)
        zoom = 1
        emphasise()
        turnToFocus()
        onStep?(steps[index])
    }

    private func wholeObject() {
        currentStep = nil
        focusKeys = []
        inTheWay = []
        zoom = 1
        emphasise()
    }

    private func emphasise() {
        let ghost = currentStep.map { steps.indices.contains($0) ? steps[$0].ghost : [] } ?? []
        model.emphasise(focus: focusKeys.map(model.name(of:)), ghost: ghost, inTheWay: inTheWay)
    }

    private func resetView() {
        azimuth = 0.6
        elevation = 0.32
        zoom = 1
        touched = false
        turned = 0
    }

    /// Looks from `turn` radians round from the usual side.
    func lookFrom(_ turn: Float) {
        touched = true
        azimuth = 0.6 + turn
        pose.azimuth = azimuth
        refresh()
    }

    func reset() {
        wholeObject()
        resetView()
        refresh()
    }

    /// Picks the nearest side from which the focused parts can actually be seen.
    private func turnToFocus() {
        model.normalise()
        model.update(time: time, delta: 0, still: true)
        let keys = model.family(focusKeys.map(model.name(of:)))
        guard !keys.isEmpty else { return }
        let all = model.boxes().flatMap { $0 }
        var tried: [(score: Float, broad: Float, azimuth: Float, elevation: Float)] = []
        for step in 0..<16 {
            let turn = Float(step) / 16 * 2 * .pi
            let offset = turn > .pi ? turn - 2 * .pi : turn
            for height in [Float(0.22), 0.55, 0.95] {
                let candidate = goal(azimuth: pose.azimuth + offset, elevation: height, size: size, turning: false)
                let score = model.view(of: keys, from: candidate.eye).seen - 0.07 * abs(offset) / .pi - 0.08 * abs(height - 0.32)
                // How wide the object spreads from here: end on, it says little.
                let side = simd_normalize(simd_cross([0, 1, 0], candidate.direction))
                let across = all.map { simd_dot($0, side) }
                tried.append((score, (across.max() ?? 0) - (across.min() ?? 0), pose.azimuth + offset, height))
            }
        }
        let widest = max(1e-4, tried.map(\.broad).max() ?? 0)
        let best = tried.max { $0.score + 0.25 * $0.broad / widest < $1.score + 0.25 * $1.broad / widest }
        guard let best else { return }
        (azimuth, elevation) = (best.azimuth, best.elevation)
        inTheWay = model.view(of: keys, from: goal(azimuth: azimuth, elevation: elevation, size: size, turning: false).eye).blockers
        emphasise()
    }

    private func goal(azimuth: Float, elevation: Float, size: CGSize, turning: Bool) -> Model3DPose {
        var state = state(size: size)
        Model3DLayout.frames(&state)
        let stage = Model3DLayout.stage(state, focused: !focusKeys.isEmpty)
        let aspect = size.width / max(1, size.height)
        let all = model.boxes().flatMap { $0 }
        let whole = Model3DPose.framing(all, azimuth: azimuth, elevation: elevation, stage: stage, aspect: aspect, turning: turning)
        var result = whole
        if !focusKeys.isEmpty {
            let points = model.boxes(model.family(focusKeys.map(model.name(of:)))).flatMap { $0 }
            if !points.isEmpty {
                result = Model3DPose.framing(points, azimuth: azimuth, elevation: elevation, stage: stage, aspect: aspect, turning: false)
                // Only a little closer: cutting the object off at the panel's edge costs more than a bigger part gains.
                result.distance = min(whole.distance, max(result.distance, whole.distance * 0.86))
                result.target = simd_mix(whole.target, result.target, SIMD3(repeating: 0.3))
                result = Self.within(size, all, from: whole, towards: result)
            }
        }
        result.distance *= zoom
        return result
    }

    /// As far from `whole` towards `wanted` as keeps every point clear of the panel's soft edge.
    private static func within(_ size: CGSize, _ points: [SIMD3<Float>], from whole: Model3DPose, towards wanted: Model3DPose) -> Model3DPose {
        let safe = CGRect(origin: .zero, size: size).insetBy(dx: 18, dy: 18)
        for amount in [Float(1), 0.66, 0.33] {
            var pose = wanted
            pose.distance = whole.distance + (wanted.distance - whole.distance) * amount
            pose.target = whole.target + (wanted.target - whole.target) * amount
            if points.allSatisfy({ pose.project($0, in: size).map(safe.contains) == true }) { return pose }
        }
        return whole
    }

    // MARK: Frames

    func tick(_ delta: Double) {
        time += delta
        let busy = model.update(time: time, delta: delta, still: reduceMotion)
        let turning = !touched && focusKeys.isEmpty && currentStep == nil && (isBuilding || turned < Self.turnLimit)
        if turning, !reduceMotion, !model.isEmpty {
            if !isBuilding { turned += delta }
            azimuth += Float(delta) * 0.2
            pose.azimuth += Float(delta) * 0.2
        }
        if !model.isEmpty {
            let ease = needsSnap || reduceMotion ? 1 : Float(1 - exp(-delta * 5))
            pose.azimuth += (azimuth - pose.azimuth) * ease
            pose.elevation += (elevation - pose.elevation) * ease
            let goal = goal(azimuth: pose.azimuth, elevation: pose.elevation, size: size, turning: turning)
            pose.distance += (goal.distance - pose.distance) * ease
            pose.target += (goal.target - pose.target) * ease
            needsSnap = false
            model.normalise()
            model.place(pose)
        }
        trackPointer()
        refresh()
        let active = isBuilding || hovering || (turning && !reduceMotion)
            || abs(azimuth - pose.azimuth) > 0.001 || abs(elevation - pose.elevation) > 0.001
        frameRate = active ? 60 : busy ? 30 : 12
        let rate = frameRate
        if let link, link.preferredFrameRateRange.preferred != rate {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(24, rate), maximum: rate, preferred: rate)
        }
    }

    private func state(size: CGSize) -> Model3DChromeState {
        var state = Model3DChromeState()
        state.size = size
        state.title = title.isEmpty ? "3D model" : title
        state.isBuilding = isBuilding
        state.placeholder = isBuilding && model.isEmpty
        state.isProblem = message != nil
        state.status = message ?? (!isBuilding ? nil : latest.map { "Adding \($0)" } ?? (model.isEmpty ? "Taking shape…" : "Changing it…"))
        if let step = currentStep, steps.indices.contains(step) {
            state.card = Model3DCardInfo(title: steps[step].title, text: steps[step].text, index: step, count: steps.count)
        }
        state.tourCount = isBuilding || currentStep != nil ? 0 : steps.count
        state.closeShown = hovering || (model.isEmpty && !isBuilding)
        return state
    }

    private func composed(size: CGSize, pose: Model3DPose) -> Model3DChromeState {
        var state = state(size: size)
        Model3DLayout.frames(&state)
        let shown = focusKeys.filter { model.part(named: model.name(of: $0))?.isMinor == false }
        // "blades 1" to "blades 4" share one label.
        let groups = Dictionary(grouping: shown, by: Self.family)
        let items = shown.filter { groups[Self.family($0)]?.first == $0 }.prefix(6).compactMap { key -> (id: String, text: String, anchor: CGPoint)? in
            let members = groups[Self.family(key)] ?? [key]
            let middle = members[members.count / 2]
            guard let point = model.anchor(of: middle, towards: pose.eye), let spot = pose.project(point, in: size) else { return nil }
            let inside = CGRect(origin: .zero, size: size).insetBy(dx: 6, dy: 6)
            let name = model.name(of: key)
            return inside.contains(spot) ? (key, members.count > 1 ? Self.family(name) : name, spot) : nil
        }
        if !items.isEmpty {
            let top = (state.status == nil ? state.pill.maxY : state.statusRect.maxY) + 6
            let bottom = state.card == nil ? size.height - 46 : state.cardRect.minY - 6
            let object = bounds(model.family(shown.map(model.name(of:))), pose: pose, size: size).reduce(CGRect.null) { $0.union($1) }
            // What each label's own parts cover, so the other leaders can go round it.
            let others = Dictionary(uniqueKeysWithValues: items.map { item in
                let members = groups[Self.family(item.id)] ?? [item.id]
                let own = model.family(members.map(model.name(of:))).filter { !model.isBulk($0) }
                return (item.id, bounds(own, pose: pose, size: size))
            })
            state.labels = Model3DLayout.labels(items, around: object.isNull ? CGRect(origin: items[0].anchor, size: .zero) : object,
                                                avoiding: others,
                                                in: CGRect(x: 6, y: top, width: size.width - 12, height: max(40, bottom - top)))
        }
        return state
    }

    private static func family(_ name: String) -> String {
        let stem = name.reversed().drop { $0.isNumber || $0 == " " }
        return stem.isEmpty ? name : String(stem.reversed())
    }

    /// The outline of each solid on the panel.
    private func bounds(_ keys: Set<String>? = nil, pose: Model3DPose, size: CGSize) -> [CGRect] {
        model.boxes(keys).compactMap { box in
            let points = box.compactMap { pose.project($0, in: size) }
            guard let first = points.first else { return nil }
            return points.reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
        }
    }

    private func refresh() {
        guard isVisible else { return }
        let state = composed(size: size, pose: pose)
        if state != chrome.state { chrome.state = state }
        view?.setAccessibilityLabel("3D model of \(title). \(partNames.prefix(12).joined(separator: ", "))")
    }

    // MARK: Pointer

    /// The panel takes the pointer only over the object and its controls; elsewhere it goes to the app below.
    private func trackPointer() {
        guard let panel, panel.isVisible, !RotWindowPolicy.drawsInvisibly else { return }
        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x - panel.frame.minX, y: panel.frame.maxY - mouse.y)
        let held = view?.isDragging == true || drag != nil
        let onObject = panel.frame.contains(mouse) && bounds(pose: pose, size: size).contains { $0.insetBy(dx: -12, dy: -12).contains(point) }
        let onControl = chrome.state.controls.contains { $0.insetBy(dx: -4, dy: -4).contains(point) }
        hovering = held || onObject || onControl
        panel.ignoresMouseEvents = !hovering
    }

    private func orbit(_ dx: CGFloat, _ dy: CGFloat) {
        touched = true
        azimuth -= Float(dx) * 0.01
        elevation = min(1.35, max(-0.5, elevation + Float(dy) * 0.008))
        pose.azimuth = azimuth
        pose.elevation = elevation
    }

    private func magnify(_ factor: CGFloat) {
        touched = true
        zoom = min(3, max(0.35, zoom * Float(min(1.5, max(0.6, factor)))))
    }

    private func click(_ point: CGPoint) {
        touched = true
        let z = pose.direction, x = simd_normalize(simd_cross([0, 1, 0], z)), y = simd_cross(z, x)
        let t = tan(Model3DScene.fieldOfView / 2 * .pi / 180)
        let nx = Float(point.x / size.width) * 2 - 1, ny = 1 - Float(point.y / size.height) * 2
        let ray = simd_normalize(x * (nx * t * Float(size.width / size.height)) + y * (ny * t) - z)
        if let key = model.part(from: pose.eye, to: pose.eye + ray * pose.distance * 4) {
            show(.focus([model.name(of: key)]))
        } else if !focusKeys.isEmpty, currentStep == nil {
            show(.focus([]))
        }
    }

    // MARK: Window

    private func userClose() {
        close()
        onClosed?()
    }

    public func close() {
        userClosed = true
        guard isVisible else { return }
        isVisible = false
        isBuilding = false
        link?.invalidate()
        link = nil
        panel?.orderOut(nil)
        wholeObject()
        onExclusionRectChanged?(nil)
    }

    private func present() {
        let panel = panel ?? makePanel()
        let appearing = !isVisible
        isVisible = true
        if appearing {
            if let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame, !moved || !area.intersects(panel.frame) {
                panel.setFrame(Self.frame(in: area), display: false)
            }
            size = panel.frame.size
            view?.layer?.mask?.frame = CGRect(origin: .zero, size: size)
            view?.layer?.mask?.contents = Model3DStudio.edges(size)
            needsSnap = true
        }
        refresh()
        guard appearing else { return }
        panel.rotOrderFront()
        if !RotWindowPolicy.isHeadless, link == nil {
            link = view?.displayLink(target: ticker, selector: #selector(Model3DTicker.step(_:)))
            link?.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 60)
            link?.add(to: .main, forMode: .common)
        }
        onExclusionRectChanged?(panel.frame)
    }

    /// Lower right: clear of the orb and the reply at top centre.
    static func frame(in area: CGRect) -> CGRect {
        let object = min(720, max(300, area.height * 0.46))
        let height = min(area.height - 140, object + 130).rounded()
        let width = min(area.width - 32, max(380, object * 1.15)).rounded()
        return CGRect(x: (area.maxX - width - 16).rounded(), y: (area.minY + 12).rounded(), width: width, height: max(260, height))
    }

    private func makePanel() -> NSPanel {
        let panel = Model3DPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.configureAsLive(level: .lessonCard)
        panel.sharingType = sharingType
        panel.title = "3D model"

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        let view = Model3DView(frame: container.bounds, options: nil)
        view.autoresizingMask = [.width, .height]
        view.scene = model.scene
        view.pointOfView = model.camera
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.onDrag = { [weak self] in self?.orbit($0, $1) }
        view.onZoom = { [weak self] in self?.magnify($0) }
        view.onClick = { [weak self] in self?.click($0) }
        view.onReset = { [weak self] in self?.reset() }
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        // A soft shade behind the object keeps pale parts legible on a white page.
        view.wantsLayer = true
        view.shadow = NSShadow()
        view.layer?.shadowOpacity = 0.3
        view.layer?.shadowRadius = 14
        view.layer?.shadowOffset = CGSize(width: 0, height: -6)
        view.layer?.mask = CALayer()
        container.addSubview(view)

        let overlay = Model3DOverlay(rootView: Model3DChromeRoot(model: chrome))
        overlay.frame = container.bounds
        overlay.autoresizingMask = [.width, .height]
        overlay.sizingOptions = []
        overlay.controls = { [weak chrome] in chrome?.state.controls ?? [] }
        container.addSubview(overlay)
        panel.contentView = container
        self.view = view
        self.panel = panel
        return panel
    }

    private func dragged() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        let start = drag ?? (mouse, panel.frame.origin)
        drag = start
        moved = true
        panel.setFrameOrigin(NSPoint(x: start.origin.x + mouse.x - start.mouse.x, y: start.origin.y + mouse.y - start.mouse.y))
        onExclusionRectChanged?(panel.frame)
    }

    // MARK: Pictures

    /// The panel as it would look with everything settled. Needs no window.
    public func snapshot(size: CGSize) -> NSImage? {
        guard size.width >= 40, size.height >= 40, size.width <= 4096, size.height <= 4096,
              let device = renderer?.device ?? MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = renderer ?? SCNRenderer(device: device, options: nil)
        self.renderer = renderer
        model.normalise()
        model.update(time: time, delta: 0, still: true, settle: true)
        var shot = goal(azimuth: azimuth, elevation: elevation, size: size, turning: false)
        if model.isEmpty { shot = pose }
        model.place(shot)
        defer { if !model.isEmpty { model.place(pose) } }
        renderer.scene = model.scene
        renderer.pointOfView = model.camera
        let pixels = CGSize(width: size.width * 2, height: size.height * 2)
        let object = renderer.snapshot(atTime: 0, with: pixels, antialiasingMode: .multisampling4X)

        var state = composed(size: size, pose: shot)
        state.closeShown = state.closeShown || model.isEmpty
        let chromeRenderer = ImageRenderer(content: Model3DChrome(state: state, model: chrome).environment(\.liveStill, true))
        chromeRenderer.scale = 2
        guard let overlay = chromeRenderer.cgImage,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        // Set before the context is made, so that drawing is in points.
        bitmap.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let rect = CGRect(origin: .zero, size: size)
        NSGraphicsContext.saveGraphicsState()
        let shade = NSShadow()
        shade.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shade.shadowBlurRadius = 28
        shade.shadowOffset = NSSize(width: 0, height: -12)
        shade.set()
        object.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        if let mask = Model3DStudio.edges(size) {
            context.cgContext.saveGState()
            context.cgContext.setBlendMode(.destinationIn)
            context.cgContext.draw(mask, in: rect)
            context.cgContext.restoreGState()
        }
        NSImage(cgImage: overlay, size: size).draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }
}
