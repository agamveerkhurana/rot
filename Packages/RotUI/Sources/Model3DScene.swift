import AppKit
import RotCore
import SceneKit
import simd

/// How a part is drawn while something else is being talked about.
enum Model3DLook: Equatable {
    case normal, faded, ghost
}

enum Model3DName {
    static func key(_ name: String) -> String {
        var words = name.prefix(Model3DLimits.name).lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        while words.count > 1, ["the", "a", "an"].contains(words[0]) { words.removeFirst() }
        return words.joined(separator: " ")
    }

    private static func words(_ key: String) -> Set<String> {
        Set(key.split(separator: " ").map { $0.count > 3 && $0.hasSuffix("s") ? String($0.dropLast()) : String($0) })
    }

    /// The keys a spoken name most likely means: the exact one, else the closest kind of match.
    static func matches(_ name: String, in keys: [String]) -> [String] {
        let wanted = key(name)
        guard !wanted.isEmpty else { return [] }
        if keys.contains(wanted) { return [wanted] }
        let said = words(wanted)
        let tiers: [(Set<String>) -> Bool] = [{ $0 == said }, { said.isSubset(of: $0) }, { !$0.isEmpty && $0.isSubset(of: said) }]
        for tier in tiers {
            let found = keys.filter { tier(words($0)) }
            if !found.isEmpty { return found }
        }
        return []
    }
}

private struct Shape3D {
    let geometry: SCNGeometry?
    let low: SIMD3<Float>
    let high: SIMD3<Float>
    let samples: [SIMD3<Float>]
}

@MainActor
private final class PartNode {
    var part: ModelPart
    let key: String
    /// One per place the parent is drawn, holding this part's copies.
    var roots: [SCNNode] = []
    var geometry: SCNGeometry?
    /// One per drawn solid: the node a motion moves, the node holding the turn, and the drawn solid.
    var copies: [(motion: SCNNode, turned: SCNNode, solid: SCNNode)] = []
    var shape = Shape3D(geometry: nil, low: .zero, high: .zero, samples: [])
    var material: SCNMaterial?
    var attached: String?
    var born = 0.0
    var grey: CGFloat = 0
    var alpha: CGFloat = 1

    init(part: ModelPart, key: String) {
        self.part = part
        self.key = key
    }
}

private struct Flow {
    let key: String
    let color: String
    let holder: SCNNode
    let samples: [SIMD3<Float>]
    let lengths: [Float]
    let seconds: Double

    func point(_ fraction: Double) -> SIMD3<Float> {
        let wanted = Float(fraction) * (lengths.last ?? 0)
        var low = 0, high = lengths.count - 1
        while low + 1 < high {
            let mid = (low + high) / 2
            if lengths[mid] <= wanted { low = mid } else { high = mid }
        }
        let span = max(1e-6, lengths[high] - lengths[low])
        return simd_mix(samples[low], samples[high], SIMD3(repeating: (wanted - lengths[low]) / span))
    }
}

/// The object itself. Positions are in model units; `world` scales them to a size the lights and camera like.
@MainActor
final class Model3DScene {
    let scene = SCNScene()
    let camera = SCNNode()
    private let world = SCNNode()
    private let content = SCNNode()
    private let shadow = SCNNode()
    private var parts: [String: PartNode] = [:]
    private var order: [String] = []
    private var motions: [(key: String, motion: ModelMotion)] = []
    private var assigned: [String: [ModelMotion]] = [:]
    private var flows: [Flow] = []
    private var shapes: [String: Shape3D] = [:]
    private var looks: [String: Model3DLook] = [:]
    private var instances = 0
    private var lastBorn = 0.0
    private var shadowStale = false
    /// The boxes of everything, kept while nothing moves.
    private var measured: [[SIMD3<Float>]]?
    private(set) var scale: Float = 1
    nonisolated static let fieldOfView: Float = 28

    var isEmpty: Bool { order.isEmpty && flows.isEmpty }
    var partCount: Int { order.count }
    var names: [String] { order.compactMap { parts[$0] }.filter { !$0.part.isMinor }.map(\.part.name) }
    var isMoving: Bool { !assigned.isEmpty || !flows.isEmpty }

    init() {
        world.addChildNode(content)
        scene.rootNode.addChildNode(world)
        scene.rootNode.addChildNode(shadow)
        scene.background.contents = NSColor.clear
        scene.lightingEnvironment.contents = Model3DStudio.environment
        scene.lightingEnvironment.intensity = 1.05

        let lens = SCNCamera()
        lens.fieldOfView = CGFloat(Self.fieldOfView)
        lens.projectionDirection = .vertical
        camera.camera = lens
        scene.rootNode.addChildNode(camera)

        // The lights ride with the camera, like a studio the object turns inside.
        func light(_ type: SCNLight.LightType, _ intensity: CGFloat, _ color: NSColor, _ pitch: Float, _ yaw: Float) -> SCNLight {
            let light = SCNLight()
            light.type = type
            light.intensity = intensity
            light.color = color
            let node = SCNNode()
            node.light = light
            node.simdEulerAngles = [pitch, yaw, 0]
            camera.addChildNode(node)
            return light
        }
        let key = light(.directional, 540, NSColor(srgbRed: 1, green: 0.96, blue: 0.91, alpha: 1), -0.75, -0.55)
        key.castsShadow = true
        key.shadowMode = .forward
        key.shadowColor = NSColor.black.withAlphaComponent(0.42)
        key.shadowSampleCount = 16
        key.shadowRadius = 5
        key.shadowMapSize = CGSize(width: 2048, height: 2048)
        key.automaticallyAdjustsShadowProjection = true
        key.shadowBias = 4
        _ = light(.directional, 520, NSColor(srgbRed: 0.66, green: 0.82, blue: 1, alpha: 1), -0.35, 2.55)
        _ = light(.directional, 160, .white, 0.15, 0.9)

        let plane = SCNPlane(width: 1, height: 1)
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.writesToDepthBuffer = false
        material.isDoubleSided = true
        plane.materials = [material]
        shadow.geometry = plane
        shadow.castsShadow = false
        shadow.renderingOrder = -10
        shadow.simdEulerAngles = [-.pi / 2, 0, 0]
        shadow.isHidden = true
    }

    // MARK: Changes

    func clear() {
        content.childNodes.forEach { $0.removeFromParentNode() }
        parts = [:]
        order = []
        motions = []
        assigned = [:]
        flows = []
        shapes = [:]
        looks = [:]
        instances = 0
        lastBorn = 0
        shadow.isHidden = true
        shadowStale = false
        measured = nil
    }

    /// False when there is no room or the part has no name.
    @discardableResult
    func add(_ part: ModelPart, at time: Double) -> Bool {
        let key = Model3DName.key(part.name)
        guard !key.isEmpty, parts[key] != nil || order.count < Model3DLimits.parts else { return false }
        let node: PartNode
        if let existing = parts[key] {
            node = existing
            node.part = part
        } else {
            node = PartNode(part: part, key: key)
            parts[key] = node
            order.append(key)
            // A batch of parts still arrives one after another.
            node.born = min(time + 0.7, max(time, lastBorn + 0.045))
            lastBorn = node.born
        }
        dress(node)
        attach(node)
        for other in order.compactMap({ parts[$0] }) where other !== node && other.attached == nil && other.part.parent.map(Model3DName.key) == key {
            attach(other)
        }
        assign()
        shadowStale = true
        measured = nil
        return true
    }

    private func attach(_ node: PartNode) {
        var parent = node.part.parent.map(Model3DName.key).flatMap { parts[$0] }
        var walk = parent
        while let step = walk {
            if step === node { parent = nil; break }
            walk = step.attached.flatMap { parts[$0] }
        }
        node.attached = parent?.key
        grow(node)
    }

    private func dress(_ node: PartNode) {
        node.shape = shape(node.part.shape)
        node.geometry = node.shape.geometry?.copy() as? SCNGeometry
        node.material = node.geometry.map { _ in Model3DStudio.material(node.part) }
        if let material = node.material { node.geometry?.materials = [material] }
    }

    /// Draws a part wherever its parent is drawn, then everything hanging from it. So copies of a group carry its children.
    private func grow(_ node: PartNode) {
        let part = node.part
        instances -= node.copies.count
        node.roots.forEach { $0.removeFromParentNode() }
        node.roots = []
        node.copies = []
        let hosts = node.attached.flatMap { parts[$0] }.map { $0.copies.map(\.turned) } ?? [content]

        var transforms: [simd_float4x4] = [matrix_identity_float4x4]
        switch part.copies {
        case let .line(count, step):
            let by = Model3DSafe.vector(step)
            transforms = (0..<min(max(1, count), Model3DLimits.copies)).map { i in
                var matrix = matrix_identity_float4x4
                matrix.columns.3 = SIMD4(by * Float(i), 1)
                return matrix
            }
        case let .ring(count, axis):
            let total = min(max(1, count), Model3DLimits.copies)
            transforms = (0..<total).map { simd_float4x4(simd_quatf(angle: Float($0) / Float(total) * 2 * .pi, axis: Self.axis(axis))) }
        case nil:
            break
        }
        let turn = Self.turn(part.turn)
        for host in hosts {
            let root = SCNNode()
            for transform in transforms {
                // Every part keeps one solid; beyond that the total is capped.
                guard node.copies.isEmpty || instances + node.copies.count < Model3DLimits.instances else { break }
                let copy = SCNNode(), pivot = SCNNode(), motion = SCNNode(), turned = SCNNode(), solid = SCNNode()
                copy.simdTransform = transform
                pivot.simdPosition = Model3DSafe.vector(part.at)
                turned.simdOrientation = turn
                solid.geometry = node.geometry
                solid.name = node.key
                turned.addChildNode(solid)
                motion.addChildNode(turned)
                pivot.addChildNode(motion)
                copy.addChildNode(pivot)
                root.addChildNode(copy)
                node.copies.append((motion, turned, solid))
            }
            host.addChildNode(root)
            node.roots.append(root)
        }
        instances += node.copies.count
        paint(node, grey: node.grey, alpha: targetAlpha(node))
        for child in order.compactMap({ parts[$0] }) where child.attached == node.key { grow(child) }
    }

    private func shape(_ shape: ModelShape) -> Shape3D {
        let id = String(describing: shape)
        if let known = shapes[id] { return known }
        let mesh = Model3DShapes.mesh(shape)
        let bounds = mesh.bounds
        let step = max(1, mesh.positions.count / 14)
        let made = Shape3D(geometry: mesh.isEmpty ? nil : mesh.geometry(), low: bounds.min, high: bounds.max,
                           samples: mesh.positions.isEmpty ? [] : stride(from: 0, to: mesh.positions.count, by: step).map { mesh.positions[$0] })
        shapes[id] = made
        return made
    }

    static func axis(_ name: String) -> SIMD3<Float> {
        switch name.lowercased() {
        case "x": [1, 0, 0]
        case "z": [0, 0, 1]
        default: [0, 1, 0]
        }
    }

    /// Around x first, then y, then z.
    static func turn(_ degrees: [Double]) -> simd_quatf {
        let r = Model3DSafe.vector(degrees) * (.pi / 180)
        return simd_quatf(angle: r.z, axis: [0, 0, 1]) * simd_quatf(angle: r.y, axis: [0, 1, 0]) * simd_quatf(angle: r.x, axis: [1, 0, 0])
    }

    /// Takes the named part and what hangs from it, or the named flow.
    func remove(_ name: String) {
        var gone = Set(partsMeant(by: name, droppingFlows: true))
        var grew = true
        while grew {
            let more = order.filter { key in !gone.contains(key) && parts[key]?.attached.map(gone.contains) == true }
            gone.formUnion(more)
            grew = !more.isEmpty
        }
        for key in gone {
            instances -= parts[key]?.copies.count ?? 0
            parts[key]?.roots.forEach { $0.removeFromParentNode() }
            parts[key] = nil
            looks[key] = nil
        }
        order.removeAll(where: gone.contains)
        motions.removeAll { gone.contains($0.key) || $0.key == Model3DName.key(name) }
        assign()
        shadowStale = true
        measured = nil
    }

    /// A flow called exactly that is what was meant, unless a part is too. Loose matches try parts first.
    private func partsMeant(by name: String, droppingFlows: Bool) -> [String] {
        let key = Model3DName.key(name)
        let flow = flows.contains { $0.key == key }
        let found = flow && parts[key] == nil ? [] : Model3DName.matches(name, in: order)
        if droppingFlows {
            let gone = Set(flow ? [key] : found.isEmpty ? Model3DName.matches(name, in: flows.map(\.key)) : [])
            flows.filter { gone.contains($0.key) }.forEach { $0.holder.removeFromParentNode() }
            flows.removeAll { gone.contains($0.key) }
        }
        return found
    }

    func move(_ motion: ModelMotion) {
        func store(_ name: String) {
            let key = Model3DName.key(name)
            let kind = Self.kind(motion)
            motions.removeAll { $0.key == key && Self.kind($0.motion) == kind }
            if motions.count < Model3DLimits.parts { motions.append((key, motion)) }
        }
        switch motion {
        case let .spin(part, _, _), let .slide(part, _, _), let .swing(part, _, _, _):
            store(part)
        case let .still(part):
            let found = Set(partsMeant(by: part, droppingFlows: true))
            motions.removeAll { $0.key == Model3DName.key(part) || !found.isDisjoint(with: Model3DName.matches($0.key, in: order)) }
        case let .flow(name, path, color, size, seconds):
            addFlow(name: name, path: path, color: color, size: size, seconds: seconds)
        }
        measured = nil
        assign()
    }

    private static func kind(_ motion: ModelMotion) -> Int {
        switch motion {
        case .spin: 0
        case .slide: 1
        case .swing: 2
        case .flow: 3
        case .still: 4
        }
    }

    private func assign() {
        assigned = [:]
        for (key, motion) in motions {
            for found in Model3DName.matches(key, in: order) { assigned[found, default: []].append(motion) }
        }
        for key in order where assigned[key] == nil {
            parts[key]?.copies.forEach { $0.motion.simdTransform = matrix_identity_float4x4 }
        }
    }

    private func addFlow(name: String, path: [[Double]], color: String, size: Double, seconds: Double) {
        let key = Model3DName.key(name)
        flows.first { $0.key == key }?.holder.removeFromParentNode()
        flows.removeAll { $0.key == key }
        let points = Model3DSafe.points(path, 3)
        guard points.count >= 2, flows.count < Model3DLimits.flows else { return }
        let samples = Model3DShapes.smoothed(points, steps: max(2, min(16, 600 / points.count)))
        var lengths: [Float] = [0]
        for i in 1..<samples.count { lengths.append(lengths[i - 1] + simd_distance(samples[i - 1], samples[i])) }
        guard let total = lengths.last, total > 1e-4 else { return }
        let diameter = max(Float(Model3DSafe.size(size)), total / 400)
        let bead = SCNSphere(radius: CGFloat(diameter) / 2)
        bead.segmentCount = 16
        bead.materials = [Model3DStudio.material(ModelPart(name: name, shape: .group, color: color, finish: .glow))]
        let holder = SCNNode()
        for _ in 0..<max(4, min(Model3DLimits.beads, Int(total / (diameter * 2.4)))) {
            let node = SCNNode(geometry: bead)
            node.castsShadow = false
            holder.addChildNode(node)
        }
        content.addChildNode(holder)
        flows.append(Flow(key: key, color: color, holder: holder, samples: samples, lengths: lengths,
                          seconds: max(0.2, abs(Model3DSafe.number(seconds, 3)))))
    }

    // MARK: Time

    /// Poses motions, arrivals and colour changes. True while something is still changing on its own.
    @discardableResult
    func update(time: Double, delta: Double, still: Bool, settle: Bool = false) -> Bool {
        var busy = isMoving
        for key in order {
            guard let node = parts[key] else { continue }
            let age = settle ? 10 : time - node.born
            let settled = age > 1.2
            if !settled { busy = true }
            var size = still || settled || age < 0 ? Float(1) : Float(1 - 0.5 * exp(-7 * age) * cos(11 * age))
            // A see-through block drawn a hair small doesn't fight the faces it rests on, as a sea does its seabed.
            if node.alpha < 0.96 { size *= 0.997 }
            let seen = CGFloat(min(1, max(0, age / 0.22)))
            for copy in node.copies {
                copy.solid.simdScale = SIMD3(repeating: size)
                copy.solid.opacity = seen
            }
            let look = looks[key] ?? .normal
            let grey: CGFloat = look == .faded ? 1 : 0
            let alpha = targetAlpha(node)
            if abs(node.grey - grey) > 0.002 || abs(node.alpha - alpha) > 0.002 {
                let ease = settle || still ? 1 : CGFloat(1 - exp(-delta * 9))
                paint(node, grey: node.grey + (grey - node.grey) * ease, alpha: node.alpha + (alpha - node.alpha) * ease)
                busy = true
            }
            if let motions = assigned[key] { pose(node, motions, time: time) }
        }
        for flow in flows {
            let count = flow.holder.childNodes.count
            for (i, bead) in flow.holder.childNodes.enumerated() {
                let fraction = (time / flow.seconds + Double(i) / Double(count)).truncatingRemainder(dividingBy: 1)
                bead.simdPosition = flow.point(fraction)
            }
        }
        if busy { measured = nil }
        if shadowStale { drawShadow() }
        return busy
    }

    private func pose(_ node: PartNode, _ motions: [ModelMotion], time: Double) {
        var spun = simd_quatf(angle: 0, axis: [0, 1, 0])
        var moved = SIMD3<Float>.zero
        for motion in motions {
            switch motion {
            case let .spin(_, axis, perMinute):
                let angle = Float((time * min(600, max(-600, Model3DSafe.number(perMinute))) / 60).truncatingRemainder(dividingBy: 1)) * 2 * .pi
                spun = simd_quatf(angle: angle, axis: Self.axis(axis)) * spun
            case let .slide(_, by, seconds):
                let phase = Float((1 - cos(time / max(0.2, abs(Model3DSafe.number(seconds, 2))) * 2 * .pi)) / 2)
                moved += Model3DSafe.vector(by) * phase
            case let .swing(_, axis, degrees, seconds):
                let phase = Float(sin(time / max(0.2, abs(Model3DSafe.number(seconds, 2))) * 2 * .pi))
                spun = simd_quatf(angle: Float(Model3DSafe.number(degrees)) * .pi / 180 * phase, axis: Self.axis(axis)) * spun
            case .flow, .still:
                break
            }
        }
        for copy in node.copies {
            copy.motion.simdOrientation = spun
            copy.motion.simdPosition = moved
        }
    }

    // MARK: Looks

    private func baseAlpha(_ part: ModelPart) -> CGFloat {
        let opacity = part.opacity.isFinite ? min(1, max(0.06, part.opacity)) : 1
        return CGFloat(part.finish == .glass ? min(opacity, 0.4) : opacity)
    }

    /// Sea, ground, walls: broad enough to veil whatever is behind.
    func isBulk(_ key: String) -> Bool {
        guard let node = parts[key] else { return false }
        let size = node.shape.high - node.shape.low
        let sorted = [size.x, size.y, size.z].sorted()
        return sorted[1] * scale > 2.6
    }

    private func targetAlpha(_ node: PartNode) -> CGFloat {
        let base = baseAlpha(node.part)
        switch looks[node.key] ?? .normal {
        case .normal: return base
        case .faded: return isBulk(node.key) ? min(base, 0.5) * 0.12 : base * 0.34
        case .ghost: return isBulk(node.key) ? min(base, 0.5) * 0.08 : base * 0.12
        }
    }

    private func paint(_ node: PartNode, grey: CGFloat, alpha: CGFloat) {
        node.grey = grey
        node.alpha = alpha
        guard let material = node.material else { return }
        Model3DStudio.paint(material, node.part, grey: grey, alpha: alpha, bulk: isBulk(node.key))
        let through = alpha < 0.96
        for copy in node.copies {
            copy.solid.renderingOrder = through ? 100 : 0
            copy.solid.castsShadow = node.part.finish != .glow && alpha > 0.7
        }
    }

    /// Named parts stand out, `ghost` parts turn see-through, and the rest step back.
    func emphasise(focus: [String], ghost: [String], inTheWay: Set<String> = []) {
        let lit = family(focus), thin = family(ghost).union(inTheWay)
        looks = [:]
        for key in order {
            if thin.contains(key) { looks[key] = .ghost } else if !lit.isEmpty, !lit.contains(key) { looks[key] = .faded }
        }
        emphasiseFlows(focus, lit)
        // A shadow as heavy as before would outweigh the parts that have stepped back.
        shadow.opacity = lit.isEmpty ? 1 : 0.3
    }

    /// A flow stays bright when it was named, or when much of it runs through what is being looked at.
    private func emphasiseFlows(_ names: [String], _ lit: Set<String>) {
        guard !flows.isEmpty else { return }
        let named = Set(names.flatMap { Model3DName.matches($0, in: flows.map(\.key)) })
        let regions = boxes(lit.filter { !isBulk($0) }).map { box in
            let margin = SIMD3<Float>(repeating: 0.25 / scale)
            return (box.reduce(box[0], simd_min) - margin, box.reduce(box[0], simd_max) + margin)
        }
        for flow in flows {
            let inside = flow.samples.filter { p in regions.contains { simd_clamp(p, $0.0, $0.1) == p } }.count
            let bright = lit.isEmpty || named.contains(flow.key) || inside * 4 >= flow.samples.count
            guard let material = flow.holder.childNodes.first?.geometry?.firstMaterial else { continue }
            Model3DStudio.paint(material, ModelPart(name: flow.key, shape: .group, color: flow.color, finish: .glow),
                                grey: bright ? 0 : 1, alpha: bright ? 1 : 0.16)
        }
    }

    func isFlowBright(_ name: String) -> Bool {
        flows.first { $0.key == Model3DName.key(name) }?.holder.childNodes.first?.geometry?.firstMaterial?.writesToDepthBuffer == true
    }

    func look(of name: String) -> Model3DLook { Model3DName.matches(name, in: order).first.flatMap { looks[$0] } ?? .normal }

    /// The keys those names mean, with their minor pieces, or everything under a named group.
    func family(_ names: [String]) -> Set<String> {
        var result = Set(names.flatMap { Model3DName.matches($0, in: order) })
        var grew = !result.isEmpty
        while grew {
            let more = order.filter { key in
                guard !result.contains(key), let node = parts[key], let parent = node.attached, result.contains(parent) else { return false }
                return node.part.isMinor || parts[parent]?.shape.geometry == nil
            }
            result.formUnion(more)
            grew = !more.isEmpty
        }
        return result
    }

    func matching(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.flatMap { Model3DName.matches($0, in: order) }.filter { seen.insert($0).inserted }
    }

    func name(of key: String) -> String { parts[key]?.part.name ?? key }
    func part(named name: String) -> ModelPart? { parts[Model3DName.key(name)]?.part }
    func parent(of name: String) -> String? { parts[Model3DName.key(name)]?.attached.flatMap { parts[$0]?.part.name } }
    func copyCount(of name: String) -> Int { parts[Model3DName.key(name)]?.copies.count ?? 0 }
    var flowCount: Int { flows.count }
    func node(named name: String, copy: Int = 0) -> SCNNode? {
        guard let node = parts[Model3DName.key(name)], node.copies.indices.contains(copy) else { return nil }
        return node.copies[copy].solid
    }

    // MARK: Measuring

    private func corners(_ node: PartNode, _ copy: (motion: SCNNode, turned: SCNNode, solid: SCNNode)) -> [SIMD3<Float>] {
        guard node.shape.geometry != nil else { return [] }
        let matrix = content.simdConvertTransform(matrix_identity_float4x4, from: copy.turned)
        let low = node.shape.low, high = node.shape.high
        return (0..<8).map { i in
            let p = SIMD4<Float>(i & 1 == 0 ? low.x : high.x, i & 2 == 0 ? low.y : high.y, i & 4 == 0 ? low.z : high.z, 1)
            let moved = matrix * p
            return [moved.x, moved.y, moved.z]
        }
    }

    /// The box around each drawn solid, in model units. Nil names means everything.
    func boxes(_ keys: Set<String>? = nil) -> [[SIMD3<Float>]] {
        if keys == nil, let measured { return measured }
        var result: [[SIMD3<Float>]] = []
        for key in order where keys?.contains(key) != false {
            guard let node = parts[key] else { continue }
            for copy in node.copies {
                let points = corners(node, copy)
                if !points.isEmpty { result.append(points) }
            }
        }
        if keys == nil {
            result += flows.map(\.samples)
            measured = result
        }
        return result
    }

    /// Where a label's line should end: on the part, on the side facing the viewer.
    func anchor(of key: String, towards eye: SIMD3<Float>) -> SIMD3<Float>? {
        guard let node = parts[key] else { return nil }
        let candidates = node.copies.compactMap { copy -> SIMD3<Float>? in
            let points = corners(node, copy)
            guard !points.isEmpty else { return nil }
            return points.reduce(.zero, +) / Float(points.count)
        }
        if let nearest = candidates.min(by: { simd_distance($0, eye) < simd_distance($1, eye) }) {
            // The middle of a ring or a bent pipe is empty air, so use a point of the surface there.
            if case .torus = node.part.shape { return surface(node, towards: eye) ?? nearest }
            if case .tube = node.part.shape { return surface(node, towards: eye) ?? nearest }
            return nearest
        }
        let under = family([node.part.name]).subtracting([key])
        let all = boxes(under).flatMap { $0 }
        return all.isEmpty ? nil : all.reduce(.zero, +) / Float(all.count)
    }

    private func surface(_ node: PartNode, towards eye: SIMD3<Float>) -> SIMD3<Float>? {
        guard let turned = node.copies.first?.turned else { return nil }
        let matrix = content.simdConvertTransform(matrix_identity_float4x4, from: turned)
        let points = node.shape.samples.map { p -> SIMD3<Float> in
            let q = matrix * SIMD4(p, 1)
            return [q.x, q.y, q.z]
        }
        return points.min { simd_distance($0, eye) < simd_distance($1, eye) }
    }

    /// The part under a ray, looking through see-through ones when something solid is behind.
    func part(from eye: SIMD3<Float>, to end: SIMD3<Float>) -> String? {
        // Ray tests see nothing of changes still waiting for a render pass.
        SCNTransaction.flush()
        let hits = ray(eye, end)
        return (hits.first { $0.alpha > 0.5 } ?? hits.first)?.key
    }

    private func ray(_ from: SIMD3<Float>, _ to: SIMD3<Float>) -> [(key: String, distance: Float, alpha: CGFloat)] {
        let a = from * scale, b = to * scale
        let options: [String: Any] = [SCNHitTestOption.searchMode.rawValue: SCNHitTestSearchMode.all.rawValue,
                                      SCNHitTestOption.backFaceCulling.rawValue: false]
        return scene.rootNode.hitTestWithSegment(from: SCNVector3(a.x, a.y, a.z), to: SCNVector3(b.x, b.y, b.z), options: options)
            .compactMap { hit in
                guard let key = hit.node.name, let node = parts[key] else { return nil }
                let p = SIMD3<Float>(Float(hit.worldCoordinates.x), Float(hit.worldCoordinates.y), Float(hit.worldCoordinates.z))
                return (key, simd_distance(p, a) / scale, targetAlpha(node))
            }
            .sorted { $0.distance < $1.distance }
    }

    /// How much of those parts can be seen from `eye`, from 0 to 1, and what hides the ones that can't.
    func view(of keys: Set<String>, from eye: SIMD3<Float>) -> (seen: Float, blockers: Set<String>) {
        var total: Float = 0, count = 0
        var blockers = Set<String>()
        SCNTransaction.flush()
        for key in keys.sorted().prefix(8) {
            guard let node = parts[key], let turned = node.copies.first?.turned, !node.shape.samples.isEmpty else { continue }
            let matrix = content.simdConvertTransform(matrix_identity_float4x4, from: turned)
            var mine: Float = 0
            var hiding = Set<String>()
            for sample in node.shape.samples {
                let q = matrix * SIMD4(sample, 1)
                let point = SIMD3<Float>(q.x, q.y, q.z)
                var light: Float = 1
                let reach = simd_distance(point, eye)
                var passed = Set<String>()
                for hit in ray(eye, point) {
                    if keys.contains(hit.key) || hit.distance > reach * 0.995 { break }
                    if passed.insert(hit.key).inserted {
                        light *= 1 - Float(min(1, max(0, hit.alpha - 0.1)))
                        if hit.alpha > 0.45 { hiding.insert(hit.key) }
                    }
                }
                mine += light
            }
            total += mine
            count += node.shape.samples.count
            if mine < Float(node.shape.samples.count) * 0.4 { blockers.formUnion(hiding) }
        }
        return (count == 0 ? 1 : total / Float(count), blockers)
    }

    /// Keeps the model a comfortable size for lights and depth, whatever units it was designed in.
    func normalise() {
        let all = boxes().flatMap { $0 }
        guard let first = all.first else { return }
        let box = all.reduce((first, first)) { (simd_min($0.0, $1), simd_max($0.1, $1)) }
        let extent = (box.1 - box.0).max()
        guard extent > 1e-4 else { return }
        scale = 10 / extent
        world.simdScale = SIMD3(repeating: scale)
    }

    /// A soft pool under the object, darkest where something sits low.
    private func drawShadow() {
        shadowStale = false
        normalise()
        let boxes = boxes(Set(order.filter { parts[$0].map { baseAlpha($0.part) > 0.5 } == true }))
        let all = boxes.flatMap { $0 }
        guard let first = all.first else { shadow.isHidden = true; return }
        let box = all.reduce((first, first)) { (simd_min($0.0, $1), simd_max($0.1, $1)) }
        let size = box.1 - box.0
        let side = max(size.x, size.z, size.max() * 0.3) * 1.6
        let centre = (box.0 + box.1) / 2
        let footprints = boxes.map { points -> (CGRect, Double) in
            let low = points.reduce(points[0], simd_min), high = points.reduce(points[0], simd_max)
            let height = (low.y - box.0.y) / max(1e-4, size.y * 0.28 + side * 0.04)
            let rect = CGRect(x: Double((low.x - centre.x) / side) + 0.5, y: Double((low.z - centre.z) / side) + 0.5,
                              width: Double((high.x - low.x) / side), height: Double((high.z - low.z) / side))
            return (rect, Double(exp(-height * height)))
        }
        shadow.geometry?.firstMaterial?.diffuse.contents = Model3DStudio.shadow(footprints)
        let plane = SCNVector3(centre.x * scale, (box.0.y - size.max() * 0.004) * scale, centre.z * scale)
        shadow.position = plane
        shadow.scale = SCNVector3(side * scale, side * scale, 1)
        shadow.isHidden = false
    }

    // MARK: Camera

    func place(_ pose: Model3DPose) {
        let z = pose.direction
        let x = simd_normalize(simd_cross([0, 1, 0], z))
        let eye = pose.eye * scale
        camera.simdTransform = simd_float4x4(SIMD4(x, 0), SIMD4(simd_cross(z, x), 0), SIMD4(z, 0), SIMD4(eye, 1))
        camera.camera?.zNear = Double(max(0.05, pose.distance * scale * 0.05))
        camera.camera?.zFar = Double(pose.distance * scale * 4 + 100)
    }
}
