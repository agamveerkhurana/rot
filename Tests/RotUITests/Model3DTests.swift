import AppKit
import RotCore
import SceneKit
import SwiftUI
import Testing
import simd
import RotBrain
@testable import RotUI

@MainActor
@Suite("3D stage")
struct Model3DTests {
    private func stage(_ commands: [ModelCommand] = []) -> ModelStageController {
        RotWindowPolicy.isHeadless = true
        let stage = ModelStageController()
        stage.reduceMotionOverride = false
        commands.forEach(stage.apply)
        return stage
    }

    private func box(_ name: String, at: [Double] = [0, 0, 0], parent: String? = nil, size: Double = 1, minor: Bool = false) -> ModelCommand {
        .part(ModelPart(name: name, shape: .box(size: [size, size, size], corner: 0), at: at, parent: parent, isMinor: minor))
    }

    // MARK: Geometry

    /// Six times the enclosed volume, positive when every face is wound outward.
    private func volume(_ mesh: Model3DMesh) -> Float {
        stride(from: 0, to: mesh.indices.count, by: 3).reduce(0) { sum, i in
            let a = mesh.positions[Int(mesh.indices[i])], b = mesh.positions[Int(mesh.indices[i + 1])], c = mesh.positions[Int(mesh.indices[i + 2])]
            return sum + simd_dot(a, simd_cross(b, c)) / 6
        }
    }

    private func near(_ value: Float, _ expected: Float, _ tolerance: Float = 0.03) -> Bool { abs(value - expected) <= abs(expected) * tolerance }

    @Test("Solids are closed, wound outward and as large as they should be")
    func volumes() {
        let pi = Float.pi
        #expect(near(volume(Model3DShapes.mesh(.box(size: [2, 3, 4], corner: 0))), 24, 0.001))
        let rounded = volume(Model3DShapes.mesh(.box(size: [2, 2, 2], corner: 0.4)))
        #expect(rounded > 7.15 && rounded < 7.3, "\(rounded)")
        #expect(near(volume(Model3DShapes.mesh(.cylinder(bottom: 1, top: 1, height: 2, hole: 0))), 2 * pi))
        #expect(near(volume(Model3DShapes.mesh(.cylinder(bottom: 1, top: 1, height: 2, hole: 0.5))), 1.5 * pi))
        #expect(near(volume(Model3DShapes.mesh(.cylinder(bottom: 1, top: 0, height: 3, hole: 0))), pi))
        #expect(near(volume(Model3DShapes.mesh(.sphere(radii: [1, 2, 0.5]))), 4 / 3 * pi))
        #expect(near(volume(Model3DShapes.mesh(.capsule(radius: 0.5, height: 3))), pi * 0.25 * 2 + 4 / 3 * pi * 0.125))
        #expect(near(volume(Model3DShapes.mesh(.torus(ring: 2, pipe: 0.5))), 2 * pi * pi * 2 * 0.25))
        #expect(near(volume(Model3DShapes.mesh(.lathe(profile: [[1, 0], [1, 2]]))), 2 * pi))
        #expect(near(volume(Model3DShapes.mesh(.lathe(profile: [[1, 2], [1, 0]]))), 2 * pi))
        let square: [[Double]] = [[0, 0], [4, 0], [4, 4], [0, 4], [0, 0]]
        let hole: [[Double]] = [[1, 1], [3, 1], [3, 3], [1, 3]]
        #expect(near(volume(Model3DShapes.mesh(.extrude(outline: square, holes: [hole], depth: 1, bevel: 0))), 12, 0.001))
        let bevelled = volume(Model3DShapes.mesh(.extrude(outline: square.reversed(), holes: [hole], depth: 1, bevel: 0.2)))
        #expect(bevelled > 10.8 && bevelled < 11.9, "\(bevelled)")
        #expect(near(volume(Model3DShapes.mesh(.tube(path: [[0, 0, 0], [0, 4, 0]], radius: 0.5, smooth: false))), pi, 0.04))
        #expect(near(volume(Model3DShapes.mesh(.tube(path: [[0, 0, 0], [0, 4, 0], [4, 4, 0]], radius: 0.3, smooth: false))), pi * 0.09 * 8, 0.04))
    }

    @Test("Normals point out of the surface, inward only inside a bore")
    func normals() {
        let pipe = Model3DShapes.mesh(.cylinder(bottom: 2, top: 2, height: 2, hole: 1))
        for (p, n) in zip(pipe.positions, pipe.normals) where abs(n.y) < 0.1 {
            let radial = simd_dot(SIMD2(p.x, p.z), SIMD2(n.x, n.z))
            #expect(simd_length(SIMD2(p.x, p.z)) < 1.5 ? radial < 0 : radial > 0)
        }
        for shape in [ModelShape.box(size: [2, 1, 1], corner: 0.3), .sphere(radii: [2, 1, 1]), .capsule(radius: 1, height: 4),
                      .lathe(profile: [[1, 0], [2, 1], [0.5, 3]])] {
            let mesh = Model3DShapes.mesh(shape)
            let centre = (mesh.bounds.min + mesh.bounds.max) / 2
            #expect(zip(mesh.positions, mesh.normals).allSatisfy { simd_dot($0 - centre, $1) > -0.7 }, "\(shape)")
            #expect(volume(mesh) > 0)
        }
        let tube = Model3DShapes.mesh(.tube(path: [[0, 0, 0], [0, 5, 0]], radius: 1, smooth: true))
        for (p, n) in zip(tube.positions, tube.normals) where abs(n.y) < 0.5 {
            #expect(simd_dot(SIMD2(p.x, p.z), SIMD2(n.x, n.z)) > 0.9)
        }
    }

    @Test("Hostile data is clamped, never fatal")
    func hostile() {
        let nan = Double.nan, huge = 1e30
        let circle = (0..<5000).map { [cos(Double($0) / 800), sin(Double($0) / 800)] }
        let bowtie: [[Double]] = [[0, 0], [2, 2], [2, 0], [0, 2]]
        let shapes: [ModelShape] = [
            .box(size: [], corner: nan), .box(size: [0, -1, huge], corner: huge), .cylinder(bottom: 0, top: 0, height: 0, hole: 9),
            .cylinder(bottom: nan, top: huge, height: -2, hole: -1), .sphere(radii: []), .capsule(radius: huge, height: 0),
            .torus(ring: 0, pipe: nan), .lathe(profile: []), .lathe(profile: [[nan, 1], [1]]), .lathe(profile: circle),
            .extrude(outline: bowtie, holes: [bowtie], depth: 0, bevel: huge), .extrude(outline: circle, holes: Array(repeating: circle, count: 90), depth: 1, bevel: 0.1),
            .extrude(outline: [[0, 0], [1, 0], [2, 0]], holes: [], depth: 1, bevel: 0), .tube(path: [[0, 0, 0], [0, 0, 0]], radius: 1, smooth: true),
            .tube(path: Array(repeating: [[0, 0, 0], [1, 0, 0]], count: 3000).flatMap { $0 }, radius: huge, smooth: true)
        ]
        for shape in shapes {
            let mesh = Model3DShapes.mesh(shape)
            #expect(mesh.positions.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, "\(shape)")
            #expect(mesh.positions.count < 80_000)
        }
        let stage = stage([.start(title: String(repeating: "t", count: 5000))])
        for (i, shape) in shapes.enumerated() {
            stage.apply(.part(ModelPart(name: "p\(i)", shape: shape, at: [nan, huge], turn: [huge], color: "not a colour", opacity: nan,
                                        copies: i % 2 == 0 ? .ring(count: .max, axis: "q") : .line(count: -5, step: [nan]))))
        }
        for i in 0..<700 { stage.apply(box("many \(i)", at: [Double(i), 0, 0])) }
        stage.apply(.motion(.flow(name: "f", path: [[nan, 0, 0], [0, 0, 0], [huge, 0, 0]], color: "", size: 0, seconds: 0)))
        stage.apply(.motion(.spin(part: "p0", axis: "?", perMinute: nan)))
        for i in 0..<200 { stage.apply(.step(ModelStep(title: "\(i)", text: String(repeating: "word ", count: 4000)))) }
        stage.tick(1 / 60)
        #expect(stage.model.partCount == Model3DLimits.parts && stage.steps.count == Model3DLimits.steps)
        #expect(stage.title.count <= Model3DLimits.name + 1 && stage.steps[0].text.count <= Model3DLimits.text + 1)
        #expect(stage.pose.distance.isFinite && stage.pose.target.x.isFinite)
    }

    // MARK: Behaviour

    @Test("Replacing keeps the children, removing takes them too")
    func replaceAndRemove() {
        let stage = stage([box("Base"), box("Mast", at: [0, 1, 0], parent: "base"), box("Flag", at: [0, 1, 0], parent: "mast")])
        stage.apply(.part(ModelPart(name: "the mast", shape: .cylinder(bottom: 1, top: 1, height: 3, hole: 0), at: [0, 2, 0], parent: "base")))
        #expect(stage.model.partCount == 3 && stage.model.parent(of: "flag") == "the mast")
        #expect(stage.partNames == ["Base", "the mast", "Flag"])
        stage.apply(.remove("mast"))
        #expect(stage.partNames == ["Base"])
    }

    @Test("A child waits at the root for its parent, and cycles are ignored")
    func parents() {
        let stage = stage([box("window", at: [1, 0, 0], parent: "wall")])
        #expect(stage.model.parent(of: "window") == nil)
        stage.apply(box("wall", at: [0, 5, 0]))
        #expect(stage.model.parent(of: "window") == "wall")
        #expect(stage.model.boxes(["window"])[0].allSatisfy { $0.y > 4 })
        stage.apply(box("a", parent: "b"))
        stage.apply(box("b", parent: "a"))
        stage.apply(box("c", parent: "c"))
        stage.tick(0.1)
        // One of the two links holds, never both.
        #expect((stage.model.parent(of: "a") == nil) != (stage.model.parent(of: "b") == nil) && stage.model.parent(of: "c") == nil)
    }

    @Test("Names are matched forgivingly, exact first, and start clears")
    func names() {
        let keys = ["derrick", "drilling derrick", "front leg", "rear leg", "helipad"]
        #expect(Model3DName.matches("the Derrick", in: keys) == ["derrick"])
        #expect(Model3DName.matches("legs", in: keys) == ["front leg", "rear leg"])
        #expect(Model3DName.matches("the big helipad", in: keys) == ["helipad"])
        #expect(Model3DName.matches("submarine", in: keys).isEmpty && Model3DName.matches("", in: keys).isEmpty)
        let stage = stage([box("one"), .step(ModelStep(title: "s", text: "t")), .start(title: "Next")])
        #expect(stage.partNames.isEmpty && stage.steps.isEmpty && stage.title == "Next")
    }

    @Test("Motions wait for their part, survive its replacement and stop on still")
    func motions() throws {
        let stage = stage([.motion(.slide(part: "piston", by: [0, 4, 0], seconds: 2)), box("piston")])
        for _ in 0..<60 { stage.tick(1 / 60) }
        func height() -> Float { stage.model.boxes(["piston"])[0].map(\.y).reduce(0, +) / 8 }
        #expect(abs(height() - 4) < 0.3, "\(height())")
        stage.apply(box("piston", size: 2))
        stage.tick(1e-4)
        #expect(height() > 3)
        stage.apply(.motion(.still(part: "the piston")))
        stage.tick(0.5)
        #expect(abs(height()) < 1e-3)
        stage.apply(.motion(.flow(name: "oil", path: [[0, 0, 0], [0, 10, 0]], color: "#aa8800", size: 0.5, seconds: 2)))
        #expect(stage.model.flowCount == 1)
        let bead = try #require(stage.model.scene.rootNode.childNodes { node, _ in node.geometry is SCNSphere }.first)
        stage.tick(0.1)
        let start = bead.position.y
        stage.tick(0.2)
        #expect(abs(bead.position.y - start) > 0.5)
        stage.apply(.motion(.still(part: "oil")))
        #expect(stage.model.flowCount == 0)
    }

    @Test("Copies run in a line or round a ring, turning to face outward")
    func copies() throws {
        let stage = stage([.part(ModelPart(name: "rung", shape: .box(size: [1, 0.2, 0.2], corner: 0), copies: .line(count: 3, step: [0, 2, 0]))),
                           .part(ModelPart(name: "bolt", shape: .box(size: [0.2, 1, 3], corner: 0), at: [5, 0, 0], copies: .ring(count: 4, axis: "y")))])
        #expect(stage.model.copyCount(of: "rung") == 3 && stage.model.copyCount(of: "bolt") == 4)
        let rungs = stage.model.boxes(["rung"])
        #expect(abs(rungs[2].map(\.y).max()! - 4.1) < 1e-3)
        let quarter = stage.model.boxes(["bolt"])[1]
        let low = quarter.reduce(quarter[0], simd_min), high = quarter.reduce(quarter[0], simd_max)
        #expect(abs((low.z + high.z) / 2 + 5) < 1e-3 && high.x - low.x > 2.9 && high.z - low.z < 0.3)
    }

    @Test("A copied group carries its children, and a flow is removed by its own name")
    func copiedGroups() {
        let stage = stage([
            .part(ModelPart(name: "arm", shape: .group, at: [0, 0, 0], copies: .ring(count: 4, axis: "y"))),
            box("lamp", at: [3, 0, 0], parent: "arm"),
            .part(ModelPart(name: "oil", shape: .sphere(radii: [1, 1, 1]))),
            .motion(.flow(name: "oil flow", path: [[0, 0, 0], [0, 5, 0]], color: "#000000", size: 0.3, seconds: 2))
        ])
        #expect(stage.model.copyCount(of: "lamp") == 4)
        #expect(stage.model.boxes(["lamp"]).contains { box in abs(box.map(\.z).reduce(0, +) / 8 + 3) < 1e-3 })
        stage.apply(box("lamp", at: [5, 0, 0], parent: "arm"))
        #expect(stage.model.copyCount(of: "lamp") == 4)
        stage.apply(.remove("oil flow"))
        #expect(stage.model.flowCount == 0 && stage.partNames == ["arm", "lamp", "oil"])
        stage.apply(.remove("arm"))
        #expect(stage.partNames == ["oil"])
    }

    @Test("Focus fades the rest, ghosts turn see-through and the camera finds a clear view")
    func focus() throws {
        let stage = stage([
            .part(ModelPart(name: "engine", shape: .sphere(radii: [1, 1, 1]))),
            // A wall between the engine and the default camera.
            .part(ModelPart(name: "wall", shape: .box(size: [6, 6, 0.3], corner: 0), at: [0, 0, 3])),
            box("seat", at: [0, -4, 0])
        ])
        stage.finishBuilding()
        // Face the wall squarely.
        stage.lookFrom(-0.6)
        for _ in 0..<30 { stage.tick(1 / 30) }
        let before = stage.model.view(of: ["engine"], from: stage.pose.eye).seen
        stage.show(.focus(["the engine"]))
        #expect(stage.model.look(of: "engine") == .normal && stage.model.look(of: "wall") == .faded)
        for _ in 0..<120 { stage.tick(1 / 30) }
        let after = stage.model.view(of: ["engine"], from: stage.pose.eye).seen
        #expect(before < 0.3 && after > 0.8, "\(before) \(after) \(stage.pose)")
        #expect(stage.chrome.state.labels.map(\.text) == ["engine"])
        stage.apply(.step(ModelStep(title: "Inside", text: "Look", parts: ["engine"], ghost: ["wall"])))
        stage.show(.step(0))
        #expect(stage.model.look(of: "wall") == .ghost && stage.model.look(of: "seat") == .faded)
        stage.show(.focus([]))
        #expect(stage.model.look(of: "wall") == .normal && stage.currentStep == nil)
        // What a click would hit: straight down the z axis, the engine is behind the wall.
        #expect(stage.model.part(from: [0, 0, 20], to: [0, 0, -20]) == "wall")
    }

    @Test("The turntable rests after a minute, and a still object is drawn less often")
    func rests() {
        let stage = ModelStageController()
        stage.reduceMotionOverride = false
        stage.beginBuilding("Box")
        stage.apply(.part(ModelPart(name: "box", shape: .box(size: [1, 1, 1], corner: 0))))
        stage.finishBuilding()
        for _ in 0..<700 { stage.tick(0.1) }
        #expect(stage.frameRate == 12)
        let before = stage.pose.azimuth
        for _ in 0..<20 { stage.tick(0.1) }
        #expect(abs(stage.pose.azimuth - before) < 0.001)
        stage.apply(.motion(.spin(part: "box", axis: "y", perMinute: 10)))
        stage.tick(0.1)
        #expect(stage.frameRate == 30)
        stage.close()
    }

    @Test("It turns slowly until touched, and not at all with Reduce Motion")
    func turntable() {
        for reduced in [false, true] {
            let stage = stage()
            stage.reduceMotionOverride = reduced
            stage.apply(box("a"))
            stage.tick(0.05)
            let start = stage.pose.azimuth
            for _ in 0..<30 { stage.tick(1 / 30) }
            #expect((stage.pose.azimuth - start > 0.1) == !reduced)
        }
    }

    @Test("A tour walks forward and back within its steps")
    func tour() {
        let steps = (1...3).map { ModelCommand.step(ModelStep(title: "Step \($0)", text: "Text", parts: ["a"])) }
        let stage = stage([.start(title: "T"), box("a")] + steps + [.done])
        #expect(stage.currentStep == nil && stage.chrome.state.tourCount == 3 && !stage.isBuilding)
        stage.show(.previousStep)
        #expect(stage.currentStep == nil)
        stage.show(.nextStep)
        #expect(stage.currentStep == 0 && stage.chrome.state.card?.title == "Step 1")
        stage.show(.step(99))
        #expect(stage.currentStep == 2)
        stage.show(.nextStep)
        #expect(stage.currentStep == 2)
        stage.chrome.onNext()
        #expect(stage.currentStep == nil)
        stage.apply(.clearSteps)
        stage.show(.nextStep)
        #expect(stage.steps.isEmpty && stage.currentStep == nil)
    }

    @Test("Shows at once, reports its place, and stays closed once the user closes it")
    func lifecycle() throws {
        let stage = stage()
        var rects: [CGRect?] = []
        var closed = 0
        stage.onExclusionRectChanged = { rects.append($0) }
        stage.onClosed = { closed += 1 }
        stage.beginBuilding("Rocket")
        #expect(stage.isVisible && stage.isBuilding && stage.title == "Rocket" && stage.chrome.state.placeholder)
        #expect(rects.last.flatMap { $0 } != nil && stage.panel?.sharingType == NSWindow.SharingType.none)
        stage.apply(box("nose"))
        stage.apply(.problem("Fins are beyond me"))
        #expect(!stage.isBuilding && stage.partNames == ["nose"] && stage.chrome.state.status == "Fins are beyond me")
        stage.beginBuilding("Add fins")
        #expect(stage.title == "Rocket" && stage.partNames == ["nose"] && stage.chrome.state.status == "Changing it…")
        stage.chrome.onClose()
        #expect(!stage.isVisible && closed == 1 && rects.last == .some(nil))
        stage.apply(box("late"))
        #expect(!stage.isVisible)
        stage.show(.focus([]))
        #expect(stage.isVisible && stage.partNames == ["nose", "late"])
        stage.show(.close)
        #expect(!stage.isVisible && closed == 1)
    }

    @Test("The stage keeps clear of the top centre on small and large screens")
    func placement() {
        for area in [CGRect(x: 0, y: 0, width: 1280, height: 720), CGRect(x: 0, y: 40, width: 1440, height: 860),
                     CGRect(x: 1440, y: 0, width: 3840, height: 2100), CGRect(x: 0, y: 0, width: 800, height: 560)] {
            let frame = ModelStageController.frame(in: area)
            #expect(area.contains(frame), "\(area) \(frame)")
            #expect(frame.maxY <= area.maxY - 128)
        }
    }

    @Test("Labels never overlap each other or leave the panel")
    func labels() {
        let area = CGRect(x: 6, y: 50, width: 500, height: 300)
        let items = (0..<6).map { (id: "\($0)", text: "A rather long part name \($0)", anchor: CGPoint(x: 250 + $0, y: 200)) }
        let labels = Model3DLayout.labels(items, around: CGRect(x: 200, y: 150, width: 100, height: 100), in: area)
        #expect(labels.count == 6)
        for (i, a) in labels.enumerated() {
            #expect(area.insetBy(dx: -0.5, dy: -0.5).contains(a.rect), "\(a.rect)")
            #expect(labels.dropFirst(i + 1).allSatisfy { !$0.rect.intersects(a.rect) })
        }
    }

    @Test("A 300-part object stays quick to build and draw")
    func cost() throws {
        let stage = stage([.start(title: "Big")])
        let clock = ContinuousClock()
        let applied = clock.measure {
            for i in 0..<300 {
                let shape: ModelShape = switch i % 4 {
                case 0: .box(size: [1, Double(1 + i % 7), 1], corner: 0.1)
                case 1: .cylinder(bottom: 0.5, top: 0.3, height: Double(1 + i % 5), hole: 0.1)
                case 2: .sphere(radii: [0.6, 0.6, 0.6])
                default: .tube(path: [[0, 0, 0], [1, 1, 0], [2, 0, Double(i % 3)]], radius: 0.2, smooth: true)
                }
                stage.apply(.part(ModelPart(name: "part \(i)", shape: shape, at: [Double(i % 20) * 1.5, Double(i / 100) * 3, Double(i / 20) * 1.5])))
            }
        }
        _ = stage.snapshot(size: CGSize(width: 560, height: 520))
        var image: NSImage?
        let drawn = clock.measure { for _ in 0..<5 { image = stage.snapshot(size: CGSize(width: 560, height: 520)) } }
        let ticked = clock.measure { for _ in 0..<60 { stage.tick(1 / 60) } }
        #expect(image != nil && stage.model.partCount == 300)
        print("3D cost, 300 parts: apply \(applied / 300) each, offscreen frame \(drawn / 5), tick \(ticked / 60)")
        #expect(applied < .seconds(6))
    }

    @Test("The picture is see-through around the object and solid on it")
    func transparency() throws {
        let stage = stage([.start(title: "Ball"), .part(ModelPart(name: "ball", shape: .sphere(radii: [2, 2, 2]), color: "#ff5533")), .done])
        stage.tick(1)
        let image = try #require(stage.snapshot(size: CGSize(width: 400, height: 400)))
        let bitmap = try #require(image.representations.first as? NSBitmapImageRep)
        #expect(bitmap.colorAt(x: 10, y: 400)?.alphaComponent ?? 1 < 0.05)
        let middle = try #require(bitmap.colorAt(x: 400, y: 410))
        #expect(middle.alphaComponent > 0.95 && middle.redComponent > middle.blueComponent + 0.2, "\(middle)")
    }

    @Test("See-through pixels are never brighter than their alpha, so nothing glows over the desktop")
    func premultiplied() throws {
        let stage = stage([.part(ModelPart(name: "sea", shape: .box(size: [8, 3, 4], corner: 0), color: "#40d0ff", finish: .glass, opacity: 0.3))])
        stage.tick(2)
        let image = try #require(stage.snapshot(size: CGSize(width: 400, height: 400)))
        let bitmap = try #require(image.representations.first as? NSBitmapImageRep)
        let data = try #require(bitmap.bitmapData)
        var seen = 0, glowing = 0
        for y in 200..<600 {
            for x in 200..<600 {
                let pixel = data + y * bitmap.bytesPerRow + x * 4
                guard pixel[3] > 20, pixel[3] < 230 else { continue }
                seen += 1
                if max(pixel[0], pixel[1], pixel[2]) > UInt8(min(255, Int(pixel[3]) + 6)) { glowing += 1 }
            }
        }
        #expect(seen > 2000 && glowing < seen / 100, "\(glowing) of \(seen)")
    }

    @Test("Flows away from the subject fade with everything else")
    func flowsFade() {
        let stage = stage([box("pump", at: [0, 0, 0], size: 2), box("tank", at: [20, 0, 0], size: 2),
                           .motion(.flow(name: "water", path: [[0, -1, 0], [0, 1, 0]], color: "#0088ff", size: 0.3, seconds: 2)),
                           .motion(.flow(name: "gas", path: [[20, -1, 0], [20, 4, 0]], color: "#ffaa00", size: 0.3, seconds: 2))])
        stage.show(.focus(["pump"]))
        #expect(stage.model.isFlowBright("water") && !stage.model.isFlowBright("gas"))
        stage.show(.focus([]))
        #expect(stage.model.isFlowBright("gas"))
    }

    // MARK: - Pictures, only when a folder is given

    private func write(_ stage: ModelStageController, _ name: String, to folder: URL) throws {
        let size = CGSize(width: 580, height: 540)
        stage.tick(2)
        stage.tick(1.0 / 30)
        let image = try #require(stage.snapshot(size: size))
        for (suffix, document) in [("wall", false), ("doc", true)] {
            let renderer = ImageRenderer(content: ZStack {
                ModelBackdrop(document: document)
                Image(nsImage: image)
            }.frame(width: size.width, height: size.height))
            renderer.scale = 2
            let flat = try #require(renderer.cgImage)
            let png = try #require(NSBitmapImageRep(cgImage: flat).representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("\(name)-\(suffix).png"))
        }
    }

    /// Real replies from the designer, one `.jsonl` per request, in a folder named by ROT_MODEL_SAMPLES.
    @Test("Pictures of real replies", .enabled(if: ProcessInfo.processInfo.environment["ROT_MODEL_PICS"] != nil
                                                 && ProcessInfo.processInfo.environment["ROT_MODEL_SAMPLES"] != nil))
    func realPictures() throws {
        let environment = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: environment["ROT_MODEL_PICS"]!)
        let samples = URL(fileURLWithPath: environment["ROT_MODEL_SAMPLES"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in try FileManager.default.contentsOfDirectory(at: samples, includingPropertiesForKeys: nil).filter({ $0.pathExtension == "jsonl" }) {
            let slug = file.deletingPathExtension().lastPathComponent, stage = stage()
            var parser = ModelCommandParser()
            let text = try String(contentsOf: file, encoding: .utf8)
            (parser.feed(text) + parser.finish()).forEach(stage.apply)
            stage.finishBuilding()
            for (i, turn) in [Float(0), 1.6, 3.4].enumerated() {
                stage.lookFrom(turn)
                try write(stage, "r-\(slug)-angle\(i)", to: folder)
            }
            stage.reset()
            let names = stage.steps.first?.parts ?? Array(stage.partNames.prefix(4))
            stage.show(.focus(Array(names.prefix(4))))
            try write(stage, "r-\(slug)-focus", to: folder)
            for i in stage.steps.indices {
                stage.show(.step(i))
                try write(stage, "r-\(slug)-step\(i + 1)", to: folder)
            }
            print("\(slug): \(stage.model.partCount) parts, \(stage.steps.count) steps")
        }
    }

    @Test("Pictures of sample objects", .enabled(if: ProcessInfo.processInfo.environment["ROT_MODEL_PICS"] != nil))
    func pictures() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ROT_MODEL_PICS"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func save(_ stage: ModelStageController, _ name: String) throws { try write(stage, name, to: folder) }
        let empty = stage()
        empty.beginBuilding("Oil rig")
        try save(empty, "building-empty")

        for (slug, commands, focus) in [("rig", ModelSamples.rig, ["derrick", "helipad", "drill bit"]),
                                        ("bike", ModelSamples.bicycle, ["saddle", "chainring", "front wheel", "handlebar"]),
                                        ("jet", ModelSamples.jet, ["fan", "combustion chamber", "turbine"])] {
            let half = stage()
            commands.prefix(commands.count / 2).forEach(half.apply)
            try save(half, "\(slug)-building")
            let whole = stage(commands)
            for (i, turn) in [Float(0), 1.6, 3.4].enumerated() {
                whole.lookFrom(turn)
                try save(whole, "\(slug)-angle\(i)")
            }
            whole.reset()
            whole.show(.focus(focus))
            try save(whole, "\(slug)-focus")
            for i in whole.steps.indices {
                whole.show(.step(i))
                try save(whole, "\(slug)-step\(i + 1)")
            }
        }
    }
}

private struct ModelBackdrop: View {
    let document: Bool
    var body: some View {
        if document {
            ZStack(alignment: .topLeading) {
                Color.white
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(0..<30, id: \.self) { row in
                        Capsule().fill(Color(white: 0.86)).frame(width: [500, 540, 430, 520][row % 4], height: 8)
                    }
                }.padding(22)
            }
        } else {
            ZStack {
                LinearGradient(colors: [Color(red: 0.05, green: 0.07, blue: 0.16), Color(red: 0.14, green: 0.12, blue: 0.3), Color(red: 0.03, green: 0.05, blue: 0.1)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Ellipse().fill(Color(red: 0.3, green: 0.2, blue: 0.7).opacity(0.55)).frame(width: 420, height: 160).blur(radius: 50).offset(x: -120, y: 90)
                Ellipse().fill(Color(red: 0.05, green: 0.45, blue: 0.6).opacity(0.5)).frame(width: 300, height: 260).blur(radius: 60).offset(x: 170, y: -90)
            }
        }
    }
}

/// Three objects written by hand the way the designing model would write them.
private enum ModelSamples {
    private static func part(_ name: String, _ shape: ModelShape, _ at: [Double] = [0, 0, 0], _ color: String = "#9aa4b2", _ finish: ModelFinish = .plastic,
                             turn: [Double] = [0, 0, 0], parent: String? = nil, opacity: Double = 1, copies: ModelCopies? = nil, minor: Bool = false) -> ModelCommand {
        .part(ModelPart(name: name, shape: shape, at: at, turn: turn, parent: parent, color: color, finish: finish, opacity: opacity, copies: copies, isMinor: minor))
    }

    private static func tube(_ path: [[Double]], _ radius: Double, smooth: Bool = false) -> ModelShape { .tube(path: path, radius: radius, smooth: smooth) }
    private static func rod(_ radius: Double, _ height: Double) -> ModelShape { .cylinder(bottom: radius, top: radius, height: height, hole: 0) }
    private static func block(_ x: Double, _ y: Double, _ z: Double, _ corner: Double = 0.05) -> ModelShape { .box(size: [x, y, z], corner: corner) }

    static let rig: [ModelCommand] = {
        var all: [ModelCommand] = [
            .start(title: "Offshore oil rig"),
            part("seabed", block(13, 1.2, 4, 0.12), [0, -7.6, -1.8], "#8a6f52", .matte),
            part("cap rock", block(13, 1.5, 4, 0.1), [0, -8.95, -1.8], "#5d5a63", .matte, minor: true),
            part("oil reservoir", .sphere(radii: [4.2, 0.95, 1.6]), [0, -10.4, -0.6], "#c8891c", .plastic),
            part("bedrock", block(13, 1.2, 4, 0.12), [0, -11.9, -1.8], "#4c4049", .matte, minor: true),
            part("sea", block(13, 0.16, 8, 0.05), [0, -2.3, 0], "#2aa7d8", .glass, opacity: 0.3),
            part("legs", .cylinder(bottom: 0.42, top: 0.34, height: 9, hole: 0), [2.6, -2.6, 2], "#e7b13a", .metal, copies: .ring(count: 2, axis: "y")),
            part("rear legs", .cylinder(bottom: 0.42, top: 0.34, height: 9, hole: 0), [2.6, -2.6, -2], "#e7b13a", .metal, copies: .ring(count: 2, axis: "y"), minor: true),
            part("braces", tube([[-2.6, -5.5, 2], [2.6, -3, 2], [-2.6, -0.5, 2], [2.6, 1.4, 2]], 0.13), [0, 0, 0], "#b98a24", .metal, copies: .ring(count: 2, axis: "y"), minor: true),
            part("deck", block(7.4, 0.55, 5.6, 0.14), [0, 2.1, 0], "#d9dee6", .plastic),
            part("deck edge", block(7.6, 0.16, 5.8, 0.06), [0, 1.85, 0], "#d8442c", .plastic, minor: true),
            part("well casing", .cylinder(bottom: 0.5, top: 0.5, height: 11.6, hole: 0.34), [0, -4.1, 0], "#8d9aab", .metal, opacity: 0.35),
            part("drill pipe", rod(0.15, 14.4), [0, -2.7, 0], "#4d5866", .metal),
            part("drill bit", .lathe(profile: [[0, -0.5], [0.16, -0.32], [0.34, -0.12], [0.27, 0.1], [0.15, 0.16], [0.15, 0.32]]), [0, -10, 0], "#c9ced6", .metal),
            part("derrick", .group, [0, 2.5, 0], "#d8442c", .metal)
        ]
        for (i, c) in [[-1.0, -1.0], [1, -1], [1, 1], [-1, 1]].enumerated() {
            all.append(part("derrick leg \(i)", tube([[c[0] * 1.1, 0, c[1] * 1.1], [c[0] * 0.28, 5.2, c[1] * 0.28]], 0.09), [0, 0, 0], "#d8442c", .metal, parent: "derrick", minor: true))
        }
        for (i, height) in [1.3, 2.6, 3.9].enumerated() {
            let w = 1.1 - height / 5.2 * 0.82
            all.append(part("derrick ring \(i)", tube([[-w, height, -w], [w, height, -w], [w, height, w], [-w, height, w], [-w, height, -w]], 0.05), [0, 0, 0], "#e06a50", .metal, parent: "derrick", minor: true))
        }
        all += [
            part("crown block", block(0.8, 0.35, 0.8, 0.08), [0, 5.35, 0], "#f2f4f7", .plastic, parent: "derrick"),
            part("travelling block", block(0.42, 0.5, 0.42, 0.1), [0, 3.3, 0], "#2f3947", .metal, parent: "derrick", minor: true),
            part("crew quarters", block(2.1, 1.4, 1.9, 0.16), [-2.45, 3.2, -1.5], "#f3f5f8"),
            part("windows", block(0.26, 0.3, 0.06, 0.02), [-3.2, 3.35, -0.53], "#3fb4ff", .glow, copies: .line(count: 4, step: [0.48, 0, 0]), minor: true),
            part("helipad", rod(1.35, 0.14), [-3.35, 4.05, -1.5], "#3d8f6a", .matte),
            part("helipad mark", .extrude(outline: [[-0.5, -0.6], [-0.25, -0.6], [-0.25, -0.12], [0.25, -0.12], [0.25, -0.6], [0.5, -0.6], [0.5, 0.6], [0.25, 0.6], [0.25, 0.12], [-0.25, 0.12], [-0.25, 0.6], [-0.5, 0.6]], holes: [], depth: 0.04, bevel: 0),
                 [-3.35, 4.14, -1.5], "#ffffff", turn: [-90, 0, 0], minor: true),
            part("crane", rod(0.22, 1.7), [2.8, 3.25, 1.6], "#f08c2e", .metal),
            part("crane boom", tube([[0, 0, 0], [2.6, 1.7, 0.9]], 0.11), [2.8, 4.1, 1.6], "#f08c2e", .metal),
            part("crane cable", tube([[0, 0, 0], [0, -2.6, 0]], 0.025), [5.4, 5.8, 2.5], "#222831", .metal, minor: true),
            part("flare boom", tube([[0, 0, 0], [2.4, 1, -0.8]], 0.09), [3.2, 2.5, -2.2], "#8d9aab", .metal),
            part("flare", .lathe(profile: [[0, 0], [0.2, 0.18], [0.24, 0.4], [0.12, 0.72], [0, 1.05]]), [5.65, 3.55, -3.02], "#ff8a1f", .glow),
            part("separator tank", .capsule(radius: 0.55, height: 2.2), [2.2, 3, -1.4], "#3c78c8", .metal, turn: [0, 0, 90]),
            .motion(.flow(name: "oil", path: [[0, -10.3, 0], [0, -4, 0], [0, 2, 0], [0, 3, 0], [1.1, 3, -1.4], [2.2, 3, -1.4]], color: "#ffb21e", size: 0.3, seconds: 5)),
            .step(ModelStep(title: "The derrick", text: "This steel tower holds the drill string and lowers it, length by length, into the well.", parts: ["derrick", "crown block"])),
            .step(ModelStep(title: "Down the well", text: "The casing lines the hole. Inside it the drill pipe turns, and later carries oil up from the reservoir.", parts: ["drill pipe", "drill bit", "oil reservoir"], ghost: ["sea", "well casing"])),
            .step(ModelStep(title: "Separating the oil", text: "Gas and water are split from the oil here. Spare gas burns off safely at the flare.", parts: ["separator tank", "flare"])),
            .done
        ]
        return all
    }()

    static let bicycle: [ModelCommand] = {
        var all: [ModelCommand] = [.start(title: "Road bicycle")]
        for (name, x) in [("rear wheel", -3.2), ("front wheel", 3.3)] {
            all += [
                part(name, .group, [x, 0, 0]),
                part("\(name) tyre", .torus(ring: 2.25, pipe: 0.16), [0, 0, 0], "#1d1f24", .matte, turn: [90, 0, 0], parent: name, minor: true),
                part("\(name) rim", .torus(ring: 2.05, pipe: 0.08), [0, 0, 0], "#c9ced6", .metal, turn: [90, 0, 0], parent: name, minor: true),
                part("\(name) spokes", rod(0.018, 2.05), [0, 1.02, 0], "#dfe3e8", .metal, parent: name, copies: .ring(count: 20, axis: "z"), minor: true),
                part("\(name) hub", rod(0.16, 0.5), [0, 0, 0], "#8d9aab", .metal, turn: [90, 0, 0], parent: name, minor: true),
                .motion(.spin(part: name, axis: "z", perMinute: 20))
            ]
        }
        let red = "#d8362f"
        all += [
            part("frame", .group),
            part("top tube", tube([[-1.05, 2.55, 0], [2.25, 2.75, 0]], 0.13), [0, 0, 0], red, .metal, parent: "frame", minor: true),
            part("down tube", tube([[-0.45, -0.1, 0], [2.4, 2.3, 0]], 0.16), [0, 0, 0], red, .metal, parent: "frame", minor: true),
            part("seat tube", tube([[-0.45, -0.1, 0], [-1.15, 2.9, 0]], 0.13), [0, 0, 0], red, .metal, parent: "frame", minor: true),
            part("head tube", tube([[2.18, 2.95, 0], [2.48, 2.05, 0]], 0.18), [0, 0, 0], red, .metal, parent: "frame", minor: true),
            part("chain stays", tube([[-3.2, 0, 0.3], [-0.45, -0.1, 0.18]], 0.07), [0, 0, 0], red, .metal, parent: "frame", minor: true),
            part("chain stay far", tube([[-3.2, 0, -0.3], [-0.45, -0.1, -0.18]], 0.07), [0, 0, 0], red, .metal, parent: "frame", minor: true),
            part("seat stays", tube([[-3.2, 0, 0.3], [-1.05, 2.55, 0.08]], 0.065), [0, 0, 0], red, .metal, parent: "frame", minor: true),
            part("seat stay far", tube([[-3.2, 0, -0.3], [-1.05, 2.55, -0.08]], 0.065), [0, 0, 0], red, .metal, parent: "frame", minor: true),
            part("fork", tube([[2.48, 2.05, 0.28], [2.85, 1.1, 0.3], [3.3, 0, 0.3]], 0.085, smooth: true), [0, 0, 0], "#c9ced6", .metal),
            part("fork far", tube([[2.48, 2.05, -0.28], [2.85, 1.1, -0.3], [3.3, 0, -0.3]], 0.085, smooth: true), [0, 0, 0], "#c9ced6", .metal, minor: true),
            part("seat post", tube([[-1.15, 2.9, 0], [-1.3, 3.5, 0]], 0.07), [0, 0, 0], "#c9ced6", .metal, minor: true),
            part("saddle", .extrude(outline: [[-0.75, -0.02], [-0.6, 0.2], [0, 0.12], [0.75, 0.08], [0.78, -0.02], [0.2, -0.12], [-0.5, -0.14]], holes: [], depth: 0.42, bevel: 0.12), [-1.3, 3.6, 0], "#2b2f36", .matte),
            part("stem", tube([[2.18, 2.95, 0], [2.1, 3.5, 0], [2.55, 3.6, 0]], 0.09, smooth: true), [0, 0, 0], "#2b2f36", .metal, minor: true),
            part("handlebar", tube([[2.9, 2.8, 0.9], [3.2, 3.1, 0.95], [3.05, 3.55, 0.95], [2.55, 3.6, 0.8], [2.55, 3.6, -0.8], [3.05, 3.55, -0.95], [3.2, 3.1, -0.95], [2.9, 2.8, -0.9]], 0.08, smooth: true), [0, 0, 0], "#2b2f36", .matte),
            part("chainring", .extrude(outline: circle(0.78, teeth: 32), holes: (0..<5).map { i in
                let a = Double(i) / 5 * 2 * .pi
                return circle(0.17).map { [$0[0] + 0.4 * cos(a), $0[1] + 0.4 * sin(a)] }
            }, depth: 0.08, bevel: 0.015), [-0.45, -0.1, 0.35], "#e3e7ec", .metal),
            part("rear sprocket", .extrude(outline: circle(0.34, teeth: 16), holes: [circle(0.1)], depth: 0.08, bevel: 0.01), [-3.2, 0, 0.35], "#e3e7ec", .metal),
            part("chain", tube([[-0.45, 0.68, 0.35], [-3.2, 0.34, 0.35], [-3.56, 0, 0.35], [-3.2, -0.34, 0.35], [-0.45, -0.88, 0.35], [0.33, -0.1, 0.35], [-0.45, 0.68, 0.35]], 0.035), [0, 0, 0], "#59606b", .metal),
            part("cranks", tube([[0.35, -0.85, 0.55], [0, 0, 0.55], [0, 0, -0.55], [-0.35, 0.85, -0.55]], 0.08), [-0.45, -0.1, 0], "#3a404a", .metal),
            part("pedals", block(0.5, 0.14, 0.34, 0.05), [-0.1, -0.95, 0.78], "#1d1f24", .matte),
            part("far pedal", block(0.5, 0.14, 0.34, 0.05), [-0.8, 0.75, -0.78], "#1d1f24", .matte, minor: true),
            .motion(.spin(part: "chainring", axis: "z", perMinute: 12)),
            .step(ModelStep(title: "Pedals turn the chainring", text: "Your legs drive the cranks, which turn the big front sprocket.", parts: ["pedals", "cranks", "chainring"])),
            .step(ModelStep(title: "The chain carries it back", text: "The chain links the two sprockets, so the back wheel turns faster than your feet.", parts: ["chain", "rear sprocket"])),
            .done
        ]
        return all
    }()

    private static func circle(_ radius: Double, teeth: Int = 0) -> [[Double]] {
        let n = teeth > 0 ? teeth * 4 : 24
        return (0..<n).map { i in
            let a = Double(i) / Double(n) * 2 * .pi
            let r = teeth > 0 && i % 4 >= 2 ? radius * 0.9 : radius
            return [r * cos(a), r * sin(a)]
        }
    }

    static let jet: [ModelCommand] = {
        let along: [Double] = [0, 0, -90]
        func blade(_ length: Double, _ root: Double, _ tip: Double) -> ModelShape {
            .extrude(outline: [[-root / 2, 0], [root / 2, 0], [tip / 2, length], [-tip / 2, length]], holes: [], depth: 0.07, bevel: 0.02)
        }
        var all: [ModelCommand] = [
            .start(title: "Jet engine cross-section"),
            part("nacelle", .lathe(profile: [[2.9, -4], [3.25, -3.2], [3.3, -1], [2.7, 2.2], [2.3, 3.4], [2.18, 3.4], [2.5, 2.2], [3.02, -1], [3.02, -3.2], [2.8, -3.95], [2.9, -4]]),
                 [0, 0, 0], "#dfe6ef", .plastic, turn: along, opacity: 0.2),
            part("shaft", rod(0.24, 8), [0.2, 0, 0], "#77818f", .metal, turn: along),
            part("spinner", .lathe(profile: [[0.8, 0], [0.62, 0.45], [0.3, 0.9], [0, 1.15]]), [-3.1, 0, 0], "#e9edf2", .metal, turn: [0, 0, 90]),
            part("fan", .group, [-2.75, 0, 0]),
            part("fan hub", rod(0.8, 0.6), [0, 0, 0], "#8d9aab", .metal, turn: along, parent: "fan", minor: true),
            part("fan blades", blade(2.15, 0.5, 0.8), [0, 1.8, 0], "#3f7fe0", .metal, turn: [0, 62, 0], parent: "fan", copies: .ring(count: 20, axis: "x"), minor: true),
            part("compressor", .group, [-1.4, 0, 0])
        ]
        for stage in 0..<5 {
            let x = Double(stage) * 0.42, r = 1.55 - Double(stage) * 0.14
            all += [
                part("compressor disc \(stage)", rod(0.62 + Double(stage) * 0.04, 0.24), [x, 0, 0], "#a9b4c2", .metal, turn: along, parent: "compressor", minor: true),
                part("compressor blades \(stage)", blade(r - 0.55, 0.26, 0.2), [x, (r + 0.55) / 2 + 0.05, 0], "#54c2c9", .metal, turn: [0, 55, 0], parent: "compressor", copies: .ring(count: 24, axis: "x"), minor: true)
            ]
        }
        all += [
            part("combustion chamber", .torus(ring: 1.05, pipe: 0.42), [1.15, 0, 0], "#ff7a1a", .glow, turn: along),
            part("combustor shell", .cylinder(bottom: 1.6, top: 1.5, height: 1.3, hole: 1.46), [1.15, 0, 0], "#c9a46a", .metal, turn: along, opacity: 0.35),
            part("turbine", .group, [2.2, 0, 0])
        ]
        for stage in 0..<2 {
            let x = Double(stage) * 0.55
            all += [
                part("turbine disc \(stage)", rod(0.7, 0.26), [x, 0, 0], "#b9894f", .metal, turn: along, parent: "turbine", minor: true),
                part("turbine blades \(stage)", blade(0.75, 0.34, 0.26), [x, 1.05, 0], "#e0a33c", .metal, turn: [0, -55, 0], parent: "turbine", copies: .ring(count: 28, axis: "x"), minor: true)
            ]
        }
        all += [
            part("exhaust cone", .lathe(profile: [[0.75, 0], [0.55, 0.7], [0.2, 1.5], [0, 1.8]]), [3, 0, 0], "#8a93a0", .metal, turn: along),
            .motion(.spin(part: "fan", axis: "x", perMinute: 14)),
            .motion(.flow(name: "bypass air", path: [[-5.2, 2.45, 0], [-2, 2.55, 0], [1, 2.3, 0], [4.8, 1.75, 0]], color: "#7fd4ff", size: 0.16, seconds: 2.2)),
            .motion(.flow(name: "bypass air low", path: [[-5.2, -2.45, 0], [-2, -2.55, 0], [1, -2.3, 0], [4.8, -1.75, 0]], color: "#7fd4ff", size: 0.16, seconds: 2.2)),
            .motion(.flow(name: "hot gas", path: [[-2.2, 1.3, 0.3], [0, 1.15, 0.5], [1.2, 1.05, 0.7], [2.5, 1.2, 0.5], [4.8, 0.7, 0.2]], color: "#ffb02e", size: 0.2, seconds: 1.6)),
            .step(ModelStep(title: "Fan", text: "The big front fan pulls air in. Most of it goes around the core and gives most of the thrust.", parts: ["fan", "spinner"], ghost: ["nacelle"])),
            .step(ModelStep(title: "Compressor", text: "Rows of small blades squeeze the air before it reaches the flame.", parts: ["compressor"], ghost: ["nacelle"])),
            .step(ModelStep(title: "Combustion and turbine", text: "Fuel burns, and the hot gas spins the turbine, which drives the fan through the shaft.", parts: ["combustion chamber", "turbine", "shaft"], ghost: ["nacelle", "combustor shell"])),
            .done
        ]
        return all
    }()
}
