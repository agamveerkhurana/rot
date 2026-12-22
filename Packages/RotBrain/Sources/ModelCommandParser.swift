import RotCore
import Foundation

/// A command and the line it came from, which is how the object is remembered.
struct ModelLine: Equatable, Sendable {
    let command: ModelCommand
    let text: String
}

/// Turns the designer's streamed lines into commands. A line that is cut off or makes no sense is dropped:
/// a missing part is better than a wrong one. The dialect is data only.
public struct ModelCommandParser: Sendable {
    private var pending = ""

    public init() {}

    public mutating func feed(_ text: String) -> [ModelCommand] { lines(text).map(\.command) }
    public mutating func finish() -> [ModelCommand] { rest().map(\.command) }

    mutating func lines(_ text: String) -> [ModelLine] {
        pending += text
        var out: [ModelLine] = []
        while let end = pending.firstIndex(where: \.isNewline) {
            out += Self.read(String(pending[..<end]))
            pending.removeSubrange(...end)
        }
        // Shown as soon as its braces close, without waiting for the line end.
        if pending.hasSuffix("}"), LiveCommandParser.object(pending) != nil {
            out += Self.read(pending)
            pending = ""
        }
        return out
    }

    mutating func rest() -> [ModelLine] {
        defer { pending = "" }
        return Self.read(pending)
    }

    private static func read(_ raw: String) -> [ModelLine] {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("{") else { return [] }
        while line.hasSuffix(",") { line.removeLast() }
        let texts = LiveCommandParser.object(line) != nil ? [line] : LiveCommandParser.split(line)
        return texts.compactMap { text in
            LiveCommandParser.object(text).flatMap(command).map { ModelLine(command: $0, text: text) }
        }
    }

    private static let kinds = ["part", "start", "remove", "spin", "slide", "swing", "flow", "still", "step", "clearsteps", "problem", "done"]

    private static func command(_ object: [String: JSONValue]) -> ModelCommand? {
        let found = kinds.filter { object[$0] != nil }
        guard found.count == 1, let kind = found.first, let value = object[kind] else { return nil }
        switch kind {
        case "part": return part(object).map { .part($0) }
        case "start": return name(value).map { .start(title: $0) }
        case "remove": return name(value).map { .remove($0) }
        case "spin":
            guard let part = name(value), let axis = axis(object["axis"]),
                  let rpm = number(object["rpm"] ?? .int(10), -600...600), rpm != 0 else { return nil }
            return .motion(.spin(part: part, axis: axis, perMinute: rpm))
        case "slide":
            guard let part = name(value), let by = vector(object["by"], 3),
                  let seconds = number(object["sec"] ?? .int(2), 0.1...600) else { return nil }
            return .motion(.slide(part: part, by: by, seconds: seconds))
        case "swing":
            guard let part = name(value), let axis = axis(object["axis"]), let degrees = number(object["deg"], -360...360),
                  degrees != 0, let seconds = number(object["sec"] ?? .int(2), 0.1...600) else { return nil }
            return .motion(.swing(part: part, axis: axis, degrees: degrees, seconds: seconds))
        case "flow":
            guard let flow = name(value), let path = points(object["path"], 3, 2...200),
                  let size = number(object["size"] ?? .double(0.12), 0.005...5),
                  let seconds = number(object["sec"] ?? .int(3), 0.1...600) else { return nil }
            return .motion(.flow(name: flow, path: path, color: color(object["color"]) ?? "#3b82f6", size: size, seconds: seconds))
        case "still": return name(value).map { .motion(.still(part: $0)) }
        case "step":
            guard let title = name(value) else { return nil }
            func names(_ key: String) -> [String] { object[key]?.arrayValue?.compactMap(name) ?? [] }
            return .step(ModelStep(title: title, text: object["text"]?.stringValue ?? "", parts: names("show"), ghost: names("ghost")))
        case "clearsteps": return value == .bool(false) ? nil : .clearSteps
        case "problem": return value.stringValue.flatMap { $0.isEmpty ? nil : .problem($0) }
        default: return value == .bool(false) ? nil : .done
        }
    }

    private static let shapes = ["box", "cyl", "ball", "capsule", "torus", "lathe", "extrude", "tube", "group"]
    private static let size = 0.001...200.0, radius = 0.0...100.0

    private static func shape(_ object: [String: JSONValue]) -> ModelShape? {
        let found = shapes.filter { object[$0] != nil }
        guard found.count == 1, let kind = found.first, let value = object[kind] else { return nil }
        let list = value.arrayValue?.compactMap { number($0, 0...200) } ?? []
        let whole = list.count == value.arrayValue?.count
        switch kind {
        case "box":
            guard whole, list.count == 3, list.allSatisfy({ $0 > 0 }),
                  let corner = number(object["round"] ?? .int(0), radius) else { return nil }
            return .box(size: list, corner: min(corner, list.min()! / 2))
        case "cyl":
            guard whole, list.count == 2 || list.count == 3, let height = list.last, height > 0,
                  let hole = number(object["hole"] ?? .int(0), radius) else { return nil }
            let bottom = list[0], top = list.count == 3 ? list[1] : list[0]
            guard max(bottom, top) > hole else { return nil }
            return .cylinder(bottom: bottom, top: top, height: height, hole: hole)
        case "ball":
            if let r = number(value, size) { return .sphere(radii: [r, r, r]) }
            guard whole, list.count == 3, list.allSatisfy({ $0 > 0 }) else { return nil }
            return .sphere(radii: list)
        case "capsule":
            guard whole, list.count == 2, list.allSatisfy({ $0 > 0 }) else { return nil }
            return .capsule(radius: list[0], height: max(list[1], list[0] * 2))
        case "torus":
            guard whole, list.count == 2, list.allSatisfy({ $0 > 0 }) else { return nil }
            return .torus(ring: list[0], pipe: list[1])
        case "lathe":
            guard let profile = points(value, 2, 2...200), profile.allSatisfy({ $0[0] >= 0 }) else { return nil }
            return .lathe(profile: profile)
        case "extrude":
            guard let outline = points(value, 2, 3...200), let depth = number(object["depth"], size),
                  let bevel = number(object["bevel"] ?? .int(0), radius) else { return nil }
            var holes: [[[Double]]] = []
            if let given = object["holes"] {
                guard let list = given.arrayValue else { return nil }
                holes = list.compactMap { points($0, 2, 3...200) }
                guard holes.count == list.count else { return nil }
            }
            return .extrude(outline: outline, holes: holes, depth: depth, bevel: bevel)
        case "tube":
            guard let path = points(value, 3, 2...200), let r = number(object["r"], size) else { return nil }
            return .tube(path: path, radius: r, smooth: flag(object["smooth"]))
        default: return value == .bool(false) ? nil : .group
        }
    }

    private static func part(_ object: [String: JSONValue]) -> ModelPart? {
        guard let called = object["part"].flatMap(name), let shape = shape(object) else { return nil }
        var part = ModelPart(name: called, shape: shape)
        if let value = object["at"] {
            guard let at = vector(value, 3) else { return nil }
            part.at = at
        }
        if let value = object["turn"] {
            guard let turn = vector(value, 3, -3600...3600) else { return nil }
            part.turn = turn
        }
        if let value = object["in"] ?? object["parent"] {
            guard let parent = name(value), parent != called else { return nil }
            part.parent = parent
        }
        if object["ring"] != nil || object["row"] != nil {
            guard let copies = copies(object) else { return nil }
            part.copies = copies
        }
        part.color = color(object["color"]) ?? part.color
        part.finish = object["finish"]?.stringValue.flatMap(ModelFinish.init) ?? part.finish
        part.opacity = object["alpha"]?.doubleValue.map { min(1, max(0.05, $0)) } ?? 1
        part.isMinor = flag(object["minor"])
        return part
    }

    /// "ring":[count,"y"] or "row":[count,[x,y,z]]. The count includes the first one.
    private static func copies(_ object: [String: JSONValue]) -> ModelCopies? {
        guard (object["ring"] == nil) != (object["row"] == nil),
              let pair = (object["ring"] ?? object["row"])?.arrayValue, pair.count == 2,
              let count = number(pair[0], 2...200), count == count.rounded() else { return nil }
        if object["row"] != nil { return vector(pair[1], 3).map { .line(count: Int(count), step: $0) } }
        return pair[1].stringValue.flatMap { ["x", "y", "z"].contains($0) ? .ring(count: Int(count), axis: $0) : nil }
    }

    private static func name(_ value: JSONValue) -> String? {
        guard let text = value.stringValue?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text.count <= 80 else { return nil }
        return text
    }

    private static func axis(_ value: JSONValue?) -> String? {
        guard let value else { return "y" }
        return value.stringValue.flatMap { ["x", "y", "z"].contains($0) ? $0 : nil }
    }

    private static func flag(_ value: JSONValue?) -> Bool { value == .bool(true) || value?.doubleValue == 1 }

    private static func number(_ value: JSONValue?, _ range: ClosedRange<Double>) -> Double? {
        value?.doubleValue.flatMap { $0.isFinite && range.contains($0) ? $0 : nil }
    }

    private static func vector(_ value: JSONValue?, _ count: Int, _ range: ClosedRange<Double> = -200...200) -> [Double]? {
        guard let list = value?.arrayValue, list.count == count else { return nil }
        let numbers = list.compactMap { number($0, range) }
        return numbers.count == count ? numbers : nil
    }

    /// All or nothing: a shape with a point missing is a different shape.
    private static func points(_ value: JSONValue?, _ size: Int, _ count: ClosedRange<Int>) -> [[Double]]? {
        guard let list = value?.arrayValue, count.contains(list.count) else { return nil }
        let points = list.compactMap { vector($0, size) }
        return points.count == list.count ? points : nil
    }

    /// "#rrggbb", also from "#rgb".
    private static func color(_ value: JSONValue?) -> String? {
        guard var hex = value?.stringValue?.lowercased(), hex.hasPrefix("#") else { return nil }
        hex.removeFirst()
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        return hex.count == 6 && hex.allSatisfy(\.isHexDigit) ? "#" + hex : nil
    }
}
