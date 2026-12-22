import RotCore
import Foundation
import SceneKit
import simd

/// What a designed object may contain. Anything beyond is trimmed, never refused.
enum Model3DLimits {
    static let parts = 600
    static let copies = 200
    static let instances = 3000
    static let points = 256
    static let holes = 32
    static let steps = 40
    static let flows = 24
    static let beads = 60
    static let extent = 1000.0
    static let thinnest = 0.001
    static let name = 80
    static let text = 600
}

/// Turns anything the designer writes into numbers that are safe to build with.
enum Model3DSafe {
    static func number(_ value: Double, _ fallback: Double = 0) -> Double {
        value.isFinite ? min(Model3DLimits.extent, max(-Model3DLimits.extent, value)) : fallback
    }

    static func size(_ value: Double) -> Double { max(Model3DLimits.thinnest, abs(number(value, 1))) }

    static func vector(_ values: [Double]) -> SIMD3<Float> {
        func at(_ i: Int) -> Float { i < values.count ? Float(number(values[i])) : 0 }
        return [at(0), at(1), at(2)]
    }

    static func points(_ raw: [[Double]], _ dimensions: Int) -> [SIMD3<Float>] {
        var result: [SIMD3<Float>] = []
        for values in raw.prefix(Model3DLimits.points) where values.count >= dimensions && values.prefix(dimensions).allSatisfy(\.isFinite) {
            let point = vector(Array(values.prefix(dimensions)))
            if let last = result.last, simd_distance(last, point) < 1e-5 { continue }
            result.append(point)
        }
        return result
    }
}

/// A triangle mesh with its own normals, so every surface is shaded the way it was meant.
struct Model3DMesh {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var indices: [Int32] = []

    var isEmpty: Bool { indices.isEmpty }

    mutating func vertex(_ p: SIMD3<Float>, _ n: SIMD3<Float>) -> Int32 {
        positions.append(p)
        let length = simd_length(n)
        normals.append(length > 1e-12 ? n / length : [0, 1, 0])
        return Int32(positions.count - 1)
    }

    /// Winds the triangle to face the way its normals do.
    mutating func triangle(_ a: Int32, _ b: Int32, _ c: Int32) {
        let pa = positions[Int(a)], pb = positions[Int(b)], pc = positions[Int(c)]
        let face = simd_cross(pb - pa, pc - pa)
        guard simd_length_squared(face) > 1e-18 else { return }
        let outward = normals[Int(a)] + normals[Int(b)] + normals[Int(c)]
        indices += simd_dot(face, outward) >= 0 ? [a, b, c] : [a, c, b]
    }

    mutating func quad(_ a: Int32, _ b: Int32, _ c: Int32, _ d: Int32) {
        triangle(a, b, c)
        triangle(a, c, d)
    }

    var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard let first = positions.first else { return (.zero, .zero) }
        return positions.reduce((first, first)) { (simd_min($0.0, $1), simd_max($0.1, $1)) }
    }

    func geometry() -> SCNGeometry {
        let points = positions.map { SCNVector3($0.x, $0.y, $0.z) }
        let directions = normals.map { SCNVector3($0.x, $0.y, $0.z) }
        return SCNGeometry(sources: [SCNGeometrySource(vertices: points), SCNGeometrySource(normals: directions)],
                           elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)])
    }
}

/// Edges sharper than this stay crisp.
private let creaseCosine: Float = 0.8

enum Model3DShapes {
    static func mesh(_ shape: ModelShape) -> Model3DMesh {
        switch shape {
        case let .box(size, corner):
            let half = SIMD3<Float>(Float(Model3DSafe.size(size.first ?? 1)), Float(Model3DSafe.size(size.count > 1 ? size[1] : 1)),
                                    Float(Model3DSafe.size(size.count > 2 ? size[2] : 1))) / 2
            return box(half: half, corner: Float(max(0, Model3DSafe.number(corner))))
        case let .cylinder(bottom, top, height, hole):
            var low = Float(abs(Model3DSafe.number(bottom, 1))), high = Float(abs(Model3DSafe.number(top, 1)))
            if max(low, high) < 1e-3 { low = 0.5; high = 0.5 }
            let h = Float(Model3DSafe.size(height)) / 2
            var bore = Float(max(0, Model3DSafe.number(hole)))
            // A bore as wide as the outside still leaves a thin wall.
            bore = min(bore, max(low, high) * 0.95)
            let rim = bore > 0 ? [SIMD2<Float>(bore, -h), [max(low, bore), -h], [max(high, bore), h], [bore, h], [bore, -h]]
                : [SIMD2<Float>(0, -h), [low, -h], [high, h], [0, h]]
            return lathe(rim, segments: 48)
        case let .sphere(radii):
            let r = (0..<3).map { Float(Model3DSafe.size($0 < radii.count ? radii[$0] : radii.first ?? 0.5)) }
            var mesh = lathe(arc(centre: [0, 0], radius: 1, from: -.pi / 2, to: .pi / 2, steps: 24), segments: 40)
            let scale = SIMD3<Float>(r[0], r[1], r[2])
            mesh.positions = mesh.positions.map { $0 * scale }
            mesh.normals = mesh.normals.map { simd_normalize($0 / scale) }
            return mesh
        case let .capsule(radius, height):
            let r = Float(Model3DSafe.size(radius))
            let straight = max(0, Float(Model3DSafe.size(height)) / 2 - r)
            return lathe(arc(centre: [0, -straight], radius: r, from: -.pi / 2, to: 0, steps: 10)
                         + arc(centre: [0, straight], radius: r, from: 0, to: .pi / 2, steps: 10), segments: 32)
        case let .torus(ring, pipe):
            let major = Float(Model3DSafe.size(ring))
            let minor = min(Float(Model3DSafe.size(pipe)), major)
            var circle = arc(centre: [major, 0], radius: minor, from: 0, to: 2 * .pi, steps: 20)
            circle[circle.count - 1] = circle[0]
            return lathe(circle, segments: 56)
        case let .lathe(profile):
            var points = Model3DSafe.points(profile, 2).map { SIMD2<Float>(abs($0.x), $0.y) }
            guard points.count >= 2 else { return Model3DMesh() }
            // An open outline is closed through the axis, which gives it its end caps.
            if simd_distance(points[0], points[points.count - 1]) > 1e-4 {
                if points[0].x > 1e-5 { points.insert([0, points[0].y], at: 0) }
                if let last = points.last, last.x > 1e-5 { points.append([0, last.y]) }
            }
            return lathe(points, segments: points.count > 60 ? 40 : 56)
        case let .extrude(outline, holes, depth, bevel):
            return extrude(outline: outline, holes: holes, depth: Float(Model3DSafe.size(depth)),
                           bevel: Float(max(0, Model3DSafe.number(bevel))))
        case let .tube(path, radius, smooth):
            return tube(Model3DSafe.points(path, 3), radius: Float(Model3DSafe.size(radius)), smooth: smooth)
        case .group:
            return Model3DMesh()
        }
    }

    // MARK: Rounded box

    static func box(half: SIMD3<Float>, corner: Float) -> Model3DMesh {
        let c = min(corner, half.min() * 0.999)
        var mesh = Model3DMesh()
        func samples(_ h: Float) -> [Float] {
            guard c > 1e-5 else { return [-h, h] }
            let turns = (0...4).map { h - c + c * tan(Float($0) / 4 * .pi / 4) }
            return turns.reversed().map { -$0 } + turns
        }
        for axis in 0..<3 {
            for side in [Float(-1), 1] {
                let u = (axis + 1) % 3, v = (axis + 2) % 3
                let us = samples(half[u]), vs = samples(half[v])
                var grid: [[Int32]] = []
                for a in us {
                    grid.append(vs.map { b in
                        var p = SIMD3<Float>.zero
                        p[axis] = side * half[axis]
                        p[u] = a
                        p[v] = b
                        var normal = SIMD3<Float>.zero
                        normal[axis] = side
                        guard c > 1e-5 else { return mesh.vertex(p, normal) }
                        let inner = simd_clamp(p, c - half, half - c)
                        normal = simd_normalize(p - inner)
                        return mesh.vertex(inner + normal * c, normal)
                    })
                }
                for i in 0..<us.count - 1 {
                    for j in 0..<vs.count - 1 { mesh.quad(grid[i][j], grid[i + 1][j], grid[i + 1][j + 1], grid[i][j + 1]) }
                }
            }
        }
        return mesh
    }

    // MARK: Lathe

    private static func arc(centre: SIMD2<Float>, radius: Float, from: Float, to: Float, steps: Int) -> [SIMD2<Float>] {
        (0...steps).map { i in
            let a = from + (to - from) * Float(i) / Float(steps)
            return centre + radius * SIMD2(cos(a), sin(a))
        }
    }

    /// Spins an outline of (radius, y) points around y.
    static func lathe(_ outline: [SIMD2<Float>], segments: Int) -> Model3DMesh {
        var points = outline
        // Read the outline as the edge of a solid, anticlockwise, so that right of travel is outside.
        var area: Float = 0
        for i in points.indices { let a = points[i], b = points[(i + 1) % points.count]; area += a.x * b.y - b.x * a.y }
        if area < 0 { points.reverse() }
        let count = points.count
        guard count >= 2 else { return Model3DMesh() }
        let closed = simd_distance(points[0], points[count - 1]) < 1e-5
        let edges: [SIMD2<Float>] = (0..<count - 1).map { i in
            let d = points[i + 1] - points[i]
            let length = simd_length(d)
            return length > 1e-7 ? SIMD2(d.y, -d.x) / length : [1, 0]
        }
        func normal(at edge: Int, neighbour: Int?) -> SIMD2<Float> {
            guard let neighbour, simd_dot(edges[edge], edges[neighbour]) > creaseCosine else { return edges[edge] }
            return simd_normalize(edges[edge] + edges[neighbour])
        }
        var mesh = Model3DMesh()
        for i in 0..<count - 1 {
            let a = points[i], b = points[i + 1]
            if a.x < 1e-5, b.x < 1e-5 { continue }
            let na = normal(at: i, neighbour: i > 0 ? i - 1 : closed ? count - 2 : nil)
            let nb = normal(at: i, neighbour: i < count - 2 ? i + 1 : closed ? 0 : nil)
            var rings: ([Int32], [Int32]) = ([], [])
            for s in 0...segments {
                let turn = Float(s) / Float(segments) * 2 * .pi
                let c = cos(turn), t = sin(turn)
                rings.0.append(mesh.vertex([a.x * c, a.y, a.x * t], [na.x * c, na.y, na.x * t]))
                rings.1.append(mesh.vertex([b.x * c, b.y, b.x * t], [nb.x * c, nb.y, nb.x * t]))
            }
            for s in 0..<segments { mesh.quad(rings.0[s], rings.0[s + 1], rings.1[s + 1], rings.1[s]) }
        }
        return mesh
    }

    // MARK: Tube

    static func smoothed(_ points: [SIMD3<Float>], steps: Int) -> [SIMD3<Float>] {
        guard points.count > 2 else { return points }
        let closed = simd_distance(points[0], points[points.count - 1]) < 1e-4
        let n = points.count
        func at(_ i: Int) -> SIMD3<Float> {
            if closed { return points[((i % (n - 1)) + (n - 1)) % (n - 1)] }
            if i < 0 { return 2 * points[0] - points[1] }
            if i >= n { return 2 * points[n - 1] - points[n - 2] }
            return points[i]
        }
        var result: [SIMD3<Float>] = []
        for i in 0..<n - 1 {
            let p0 = at(i - 1), p1 = at(i), p2 = at(i + 1), p3 = at(i + 2)
            for s in 0..<steps {
                let t = Float(s) / Float(steps)
                var p = 2 * p1
                p += (p2 - p0) * t
                p += (2 * p0 - 5 * p1 + 4 * p2 - p3) * (t * t)
                p += (3 * p1 - p0 - 3 * p2 + p3) * (t * t * t)
                result.append(p / 2)
            }
        }
        result.append(points[n - 1])
        return result
    }

    static func tube(_ raw: [SIMD3<Float>], radius: Float, smooth: Bool) -> Model3DMesh {
        let points = smooth ? smoothed(raw, steps: max(2, min(12, 480 / max(1, raw.count)))) : raw
        guard points.count >= 2 else { return Model3DMesh() }
        let closed = points.count > 3 && simd_distance(points[0], points[points.count - 1]) < 1e-4
        let directions: [SIMD3<Float>] = (0..<points.count - 1).map {
            let d = points[$0 + 1] - points[$0]
            return simd_length(d) > 1e-7 ? simd_normalize(d) : [0, 1, 0]
        }
        let sides = points.count > 120 ? 14 : 24
        var mesh = Model3DMesh()
        var side: SIMD3<Float> = abs(directions[0].y) < 0.9 ? [0, 1, 0] : [1, 0, 0]
        var ends: (start: [Int32], end: [Int32]) = ([], [])
        for (i, along) in directions.enumerated() {
            // Carry the frame along the path so the tube never twists.
            var u = side - along * simd_dot(side, along)
            if simd_length_squared(u) < 1e-8 { u = simd_cross(along, abs(along.x) < 0.9 ? [1, 0, 0] : [0, 0, 1]) }
            u = simd_normalize(u)
            side = u
            let v = simd_cross(along, u)
            // Both ends of a segment are cut on the plane that halves the corner, so neighbours meet exactly.
            func plane(_ joint: Int) -> SIMD3<Float> {
                let before = joint > 0 ? directions[joint - 1] : closed ? directions[directions.count - 1] : along
                let after = joint < directions.count ? directions[joint] : closed ? directions[0] : along
                let sum = before + after
                return simd_length_squared(sum) > 0.05 ? simd_normalize(sum) : along
            }
            func ring(_ joint: Int) -> [Int32] {
                let cut = plane(joint)
                let slope = simd_dot(along, cut)
                // A corner sharper than the crease keeps separate normals per side.
                let soft = joint > 0 && joint < directions.count && simd_dot(directions[joint - 1], directions[joint]) > creaseCosine
                return (0...sides).map { s in
                    let angle = Float(s) / Float(sides) * 2 * .pi
                    let out = u * cos(angle) + v * sin(angle)
                    var p = points[joint] + out * radius
                    if abs(slope) > 0.3 { p -= along * (simd_dot(out * radius, cut) / slope) }
                    let normal = soft ? out - cut * simd_dot(out, cut) : out
                    return mesh.vertex(p, normal)
                }
            }
            let start = ring(i), end = ring(i + 1)
            if i == 0 { ends.start = start }
            if i == directions.count - 1 { ends.end = end }
            for s in 0..<sides { mesh.quad(start[s], start[s + 1], end[s + 1], end[s]) }
        }
        if !closed {
            for (ring, joint, normal) in [(ends.start, 0, -directions[0]), (ends.end, points.count - 1, directions[directions.count - 1])] {
                let centre = mesh.vertex(points[joint], normal)
                let rim = ring.map { mesh.vertex(mesh.positions[Int($0)], normal) }
                for s in 0..<sides { mesh.triangle(centre, rim[s], rim[s + 1]) }
            }
        }
        return mesh
    }

    // MARK: Extrude

    static func area(_ polygon: [SIMD2<Float>]) -> Float {
        polygon.indices.reduce(0) { sum, i in
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            return sum + (a.x * b.y - b.x * a.y) / 2
        }
    }

    private static func loop(_ raw: [[Double]], anticlockwise: Bool) -> [SIMD2<Float>]? {
        var points = Model3DSafe.points(raw, 2).map { SIMD2($0.x, $0.y) }
        if points.count > 1, simd_distance(points[0], points[points.count - 1]) < 1e-5 { points.removeLast() }
        guard points.count >= 3 else { return nil }
        let a = area(points)
        guard abs(a) > 1e-7 else { return nil }
        if (a > 0) != anticlockwise { points.reverse() }
        return points
    }

    private static func inside(_ p: SIMD2<Float>, _ polygon: [SIMD2<Float>]) -> Bool {
        var hit = false
        var j = polygon.count - 1
        for i in polygon.indices {
            let a = polygon[i], b = polygon[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { hit.toggle() }
            j = i
        }
        return hit
    }

    private static func crosses(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ d: SIMD2<Float>) -> Bool {
        func turn(_ p: SIMD2<Float>, _ q: SIMD2<Float>, _ r: SIMD2<Float>) -> Float { (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x) }
        return turn(a, b, c) * turn(a, b, d) < 0 && turn(c, d, a) * turn(c, d, b) < 0
    }

    private static func selfCrossing(_ polygon: [SIMD2<Float>]) -> Bool {
        let n = polygon.count
        for i in 0..<n {
            for j in (i + 1)..<n where crosses(polygon[i], polygon[(i + 1) % n], polygon[j], polygon[(j + 1) % n]) { return true }
        }
        return false
    }

    /// Ear clipping. Holes are first joined to the outline by a cut. Always ends, however odd the outline.
    static func triangulate(_ outline: [SIMD2<Float>], holes: [[SIMD2<Float>]]) -> (points: [SIMD2<Float>], triangles: [(Int, Int, Int)]) {
        var points = outline
        var ring = Array(outline.indices)
        for hole in holes.sorted(by: { ($0.map(\.x).max() ?? 0) > ($1.map(\.x).max() ?? 0) }) {
            guard let start = hole.indices.max(by: { hole[$0].x < hole[$1].x }) else { continue }
            let from = hole[start]
            func clear(_ to: SIMD2<Float>) -> Bool {
                for i in ring.indices where crosses(from, to, points[ring[i]], points[ring[(i + 1) % ring.count]]) { return false }
                return inside((from + to) / 2, outline)
            }
            let nearest = ring.indices.sorted { simd_distance_squared(points[ring[$0]], from) < simd_distance_squared(points[ring[$1]], from) }
            guard let bridge = nearest.first(where: { clear(points[ring[$0]]) }) ?? nearest.first else { continue }
            let base = points.count
            points += hole
            var cut = (0...hole.count).map { base + (start + $0) % hole.count }
            cut.append(ring[bridge])
            ring.insert(contentsOf: cut, at: bridge + 1)
        }
        var triangles: [(Int, Int, Int)] = []
        var guardCount = 0
        var i = 0
        while ring.count > 3, guardCount < ring.count * 2 + 8 {
            let n = ring.count
            let ia = ring[(i + n - 1) % n], ib = ring[i % n], ic = ring[(i + 1) % n]
            let a = points[ia], b = points[ib], c = points[ic]
            let convex = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x) > 1e-10
            let blocked = convex && ring.contains { index in
                let p = points[index]
                if p == a || p == b || p == c { return false }
                return inside(p, [a, b, c])
            }
            if convex && !blocked {
                triangles.append((ia, ib, ic))
                ring.remove(at: i % n)
                guardCount = 0
            } else {
                i += 1
                guardCount += 1
                // A crossed outline may have no ear left: drop a point and carry on.
                if guardCount >= n * 2 { ring.remove(at: i % n); guardCount = 0 }
            }
        }
        if ring.count == 3 { triangles.append((ring[0], ring[1], ring[2])) }
        return (points, triangles)
    }

    /// Each point moved into the solid by `amount`.
    private static func inset(_ loop: [SIMD2<Float>], by amount: Float) -> [SIMD2<Float>] {
        loop.indices.map { i in
            let a = loop[(i + loop.count - 1) % loop.count], p = loop[i], b = loop[(i + 1) % loop.count]
            let before = simd_normalize(SIMD2((p - a).y, -(p - a).x)), after = simd_normalize(SIMD2((b - p).y, -(b - p).x))
            let sum = before + after
            guard simd_length(sum) > 1e-3 else { return p - before * amount }
            let mid = simd_normalize(sum)
            return p - mid * (amount / max(0.35, simd_dot(mid, before)))
        }
    }

    static func extrude(outline: [[Double]], holes: [[[Double]]], depth: Float, bevel: Float) -> Model3DMesh {
        guard let outer = loop(outline, anticlockwise: true) else { return Model3DMesh() }
        let inner = holes.prefix(Model3DLimits.holes).compactMap { loop($0, anticlockwise: false) }
            .filter { hole in hole.allSatisfy { inside($0, outer) } }
        let loops = [outer] + inner
        var chamfer = min(bevel, depth * 0.45)
        var insets = loops
        for _ in 0..<6 where chamfer > 1e-5 {
            insets = loops.map { inset($0, by: chamfer) }
            let sound = zip(loops, insets).allSatisfy { original, moved in
                area(original) * area(moved) > 0 && (moved.count > 96 || !selfCrossing(moved))
            }
            if sound { break }
            chamfer /= 2
            insets = loops
        }
        if insets == loops { chamfer = 0 }
        let front = depth / 2
        var mesh = Model3DMesh()
        let cap = triangulate(insets[0], holes: Array(insets.dropFirst()))
        for z in [front, -front] {
            let normal = SIMD3<Float>(0, 0, z > 0 ? 1 : -1)
            let base = cap.points.map { mesh.vertex([$0.x, $0.y, z], normal) }
            for t in cap.triangles { mesh.triangle(base[t.0], base[t.1], base[t.2]) }
        }
        for (original, moved) in zip(loops, insets) {
            let n = original.count
            let edges: [SIMD2<Float>] = (0..<n).map {
                let d = original[($0 + 1) % n] - original[$0]
                return simd_normalize(SIMD2(d.y, -d.x))
            }
            for i in 0..<n {
                let j = (i + 1) % n
                func normal(_ other: Int) -> SIMD2<Float> {
                    simd_dot(edges[i], edges[other]) > creaseCosine ? simd_normalize(edges[i] + edges[other]) : edges[i]
                }
                let ni = normal((i + n - 1) % n), nj = normal(j)
                func put(_ p: SIMD2<Float>, _ z: Float, _ n: SIMD2<Float>, _ nz: Float) -> Int32 { mesh.vertex([p.x, p.y, z], [n.x, n.y, nz]) }
                let wall = front - chamfer
                mesh.quad(put(original[i], wall, ni, 0), put(original[j], wall, nj, 0), put(original[j], -wall, nj, 0), put(original[i], -wall, ni, 0))
                guard chamfer > 0 else { continue }
                for z in [Float(1), -1] {
                    mesh.quad(put(original[i], z * wall, ni * 0.7, z * 0.7), put(original[j], z * wall, nj * 0.7, z * 0.7),
                              put(moved[j], z * front, nj * 0.7, z * 0.7), put(moved[i], z * front, ni * 0.7, z * 0.7))
                }
            }
        }
        return mesh
    }
}
