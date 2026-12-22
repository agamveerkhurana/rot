import Foundation

/// The outline of one part, centred on its own origin unless said otherwise. Units are the model's own; y is up.
public enum ModelShape: Equatable, Sendable {
    /// Width, height, depth. `corner` rounds every edge.
    case box(size: [Double], corner: Double)
    /// Different radii make a cone or a taper. `hole` is the radius of a bore through it, 0 for none.
    case cylinder(bottom: Double, top: Double, height: Double, hole: Double)
    /// Radii along x, y and z.
    case sphere(radii: [Double])
    case capsule(radius: Double, height: Double)
    /// Lies flat, its axis is y.
    case torus(ring: Double, pipe: Double)
    /// [radius, y] pairs spun around the y axis: bottles, nozzles, wheels, vases.
    case lathe(profile: [[Double]])
    /// [x, y] outline pushed along z, centred in z.
    case extrude(outline: [[Double]], holes: [[[Double]]], depth: Double, bevel: Double)
    /// A round pipe or cable through [x, y, z] points, smoothed when asked.
    case tube(path: [[Double]], radius: Double, smooth: Bool)
    /// Nothing to see. Other parts can hang from it.
    case group
}

public enum ModelFinish: String, Equatable, Sendable, CaseIterable {
    case matte, plastic, metal, glass, glow
}

/// One solid drawn many times: bolts around a flange, steps of a ladder.
public enum ModelCopies: Equatable, Sendable {
    case line(count: Int, step: [Double])
    /// Evenly around an axis ("x", "y" or "z") through the parent's origin.
    case ring(count: Int, axis: String)
}

public struct ModelPart: Equatable, Sendable {
    /// Plain words, also what the user calls it. A part with a name already in use replaces that part.
    public var name: String
    public var shape: ModelShape
    /// Position of its centre in its parent, or in the model.
    public var at: [Double]
    /// Degrees around x, then y, then z.
    public var turn: [Double]
    public var parent: String?
    /// "#rrggbb".
    public var color: String
    public var finish: ModelFinish
    /// 1 is solid. Housings are often drawn see-through.
    public var opacity: Double
    public var copies: ModelCopies?
    /// Structure that never gets a label of its own.
    public var isMinor: Bool

    public init(name: String, shape: ModelShape, at: [Double] = [0, 0, 0], turn: [Double] = [0, 0, 0], parent: String? = nil,
                color: String = "#9aa4b2", finish: ModelFinish = .plastic, opacity: Double = 1, copies: ModelCopies? = nil, isMinor: Bool = false) {
        self.name = name
        self.shape = shape
        self.at = at
        self.turn = turn
        self.parent = parent
        self.color = color
        self.finish = finish
        self.opacity = opacity
        self.copies = copies
        self.isMinor = isMinor
    }
}

public enum ModelMotion: Equatable, Sendable {
    case spin(part: String, axis: String, perMinute: Double)
    /// There and back by `by`, once every `seconds`.
    case slide(part: String, by: [Double], seconds: Double)
    /// Swings `degrees` around `axis` and back.
    case swing(part: String, axis: String, degrees: Double, seconds: Double)
    /// Beads travelling through [x, y, z] points: oil, blood, current, air.
    case flow(name: String, path: [[Double]], color: String, size: Double, seconds: Double)
    case still(part: String)
}

/// One stop of a guided tour.
public struct ModelStep: Equatable, Sendable {
    public var title: String
    public var text: String
    /// These stand out and the camera turns to them. Empty shows everything.
    public var parts: [String]
    /// Drawn see-through during this step, to show what is inside.
    public var ghost: [String]

    public init(title: String, text: String, parts: [String] = [], ghost: [String] = []) {
        self.title = title
        self.text = text
        self.parts = parts
        self.ghost = ghost
    }
}

/// One line from the model that designs the object. Each is shown the moment it is complete.
public enum ModelCommand: Equatable, Sendable {
    /// Starts a new object. Without it the lines change the one on screen.
    case start(title: String)
    case part(ModelPart)
    case remove(String)
    case motion(ModelMotion)
    /// Tour steps come in order. `clearSteps` begins a new tour.
    case step(ModelStep)
    case clearSteps
    /// Said to the user when the request can't be met.
    case problem(String)
    case done
}

/// Designs 3D objects as data. Nothing it writes is ever run as code.
public protocol ModelBuilding: Sendable {
    func warmUp() async
    /// A new object, or a change to the last one, which it remembers. A second request replaces an unfinished one.
    func build(_ request: String, jpeg: Data?) async -> AsyncThrowingStream<ModelCommand, any Error>
    func interrupt() async
    func end() async
}

/// What the live conversation can do with the object on screen.
public enum ModelView: Equatable, Sendable {
    /// Turns to these parts and names them. Empty goes back to the whole object.
    case focus([String])
    case nextStep, previousStep
    /// Counted from 0.
    case step(Int)
    case close
}
