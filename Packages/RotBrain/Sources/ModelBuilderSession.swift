import RotCore
import Foundation

struct ModelLines: LineParser {
    private var parser = ModelCommandParser()
    init() {}
    mutating func feed(_ text: String) -> [ModelLine] { parser.lines(text) }
    mutating func finish() -> [ModelLine] { parser.rest() }
}

/// The object on screen as the lines that made it, without what was since replaced or removed.
struct ModelSketch: Sendable {
    private var title: String?
    private var parts: [ModelLine] = []
    private var motions: [(name: String, line: String)] = []
    private var steps: [String] = []

    var names: [String] {
        parts.compactMap { if case .part(let part) = $0.command { part.name } else { nil } }
    }

    var lines: [String] { (title.map { [$0] } ?? []) + parts.map(\.text) + motions.map(\.line) + steps }

    mutating func apply(_ line: ModelLine) {
        switch line.command {
        case .start:
            self = ModelSketch()
            title = line.text
        case .part(let part):
            if let index = index(of: part.name) { parts[index] = line } else { parts.append(line) }
        case .remove(let name): remove(name)
        case .motion(let motion):
            let name = switch motion {
            case .spin(let part, _, _), .slide(let part, _, _), .swing(let part, _, _, _), .still(let part): part
            case .flow(let name, _, _, _, _): name
            }
            motions.removeAll { $0.name == name }
            if case .still = motion { return }
            motions.append((name, line.text))
        case .step: steps.append(line.text)
        case .clearSteps: steps = []
        case .problem, .done: break
        }
    }

    private func index(of name: String) -> Int? {
        parts.firstIndex { if case .part(let part) = $0.command { part.name == name } else { false } }
    }

    /// What hangs from a removed part goes with it.
    private mutating func remove(_ name: String) {
        if let index = index(of: name) { parts.remove(at: index) }
        motions.removeAll { $0.name == name }
        let children = parts.compactMap { if case .part(let part) = $0.command, part.parent == name { part.name } else { nil } }
        children.forEach { remove($0) }
    }
}

struct ModelDialect: SessionDialect {
    typealias Parser = ModelLines
    private(set) var sketch = ModelSketch()
    private(set) var lastReply = ""
    /// Lines have arrived without the "done" that ends them.
    private var unfinished = false

    mutating func accept(_ line: ModelLine) -> ModelCommand {
        sketch.apply(line)
        switch line.command {
        case .done, .problem: unfinished = false
        default: unfinished = true
        }
        return line.command
    }

    mutating func text(for turn: LiveModelTurn, fresh: Bool) -> String {
        var notes: [String] = []
        if fresh && !sketch.lines.isEmpty {
            notes.append("The object on screen now, as the lines that made it. It is already there: send only what "
                + "changes, without start, unless a different object is asked for.\n\(sketch.lines.joined(separator: "\n"))\nEnd of object.")
        }
        if unfinished {
            notes.append("Your last reply was cut off. Only these parts are on screen: \(sketch.names.joined(separator: ", ")). "
                + "If the same object is still wanted, also send what is missing.")
        }
        return (notes + [turn.text]).joined(separator: "\n")
    }

    mutating func remember(_ turn: LiveModelTurn, reply: String, complete: Bool) {
        lastReply = reply
        // A reply that ran to its end is finished, even if "done" was left out.
        if complete { unfinished = false }
    }
}

/// Designs 3D objects with a second `claude` process, so the conversation carries on while the object grows.
public actor ModelBuilderSession: ModelBuilding {
    private let session: CLILineSession<ModelDialect>

    public init(
        model: String = "claude-opus-5-6",
        effort: String = "low",
        instructions: String = ModelBuilderSession.instructions,
        executableOverride: String? = nil,
        searchDirectories: [String]? = nil,
        silenceLimit: Duration = .seconds(150)
    ) {
        session = CLILineSession(claude: model, effort: effort, instructions: instructions, executableOverride: executableOverride,
                                 searchDirectories: searchDirectories, pictureLimit: 10, byteLimit: 8_000_000,
                                 silenceLimit: silenceLimit)
    }

    public func warmUp() async { await session.warmUp() }

    public func build(_ request: String, jpeg: Data? = nil) async -> AsyncThrowingStream<ModelCommand, any Error> {
        await session.send(.init(text: "Request: \(request)", jpeg: jpeg))
    }

    public func interrupt() async { await session.interrupt() }
    public func end() async { await session.end() }

    /// The reply just finished, exactly as written.
    var lastReply: String {
        get async { await session.dialect.lastReply }
    }

    /// The first sentence matters: without it Opus plans in silence for 12 to 25 seconds, with it the first line comes in 2.
    public static let instructions = """
    Do not think before you write: your very first output must be the start line, at once. Work each number out as you \
    write its line.

    You are a 3D modeller. You build the object in "Request:" out of simple solids. Your reply is shown live: each \
    line appears on a stage the moment you finish it, while the user watches and talks. A picture may come with a \
    request; it only shows what the user means.

    Reply ONLY with JSON objects, one per line. No other text, no comments, no code fences. Do not plan first: \
    write the start line at once, then the biggest part, and work outward.

    LINES
    {"start":"Title"}   begins a new object; first line. Never sent for a change.
    {"part":"name", SHAPE, "at":[x,y,z], "color":"#rrggbb"}   optional: "turn":[x,y,z] degrees, "in":"parent name", \
    "finish":"matte"|"plastic"|"metal"|"glass"|"glow" (default plastic), "alpha":0.3 (see-through), "minor":1
    {"remove":"name"}   removes a part and everything "in" it
    {"spin":"name","axis":"y","rpm":20}
    {"slide":"name","by":[x,y,z],"sec":3}   there and back
    {"swing":"name","axis":"z","deg":20,"sec":3}   rocks and returns
    {"still":"name"}   stops its motion
    {"flow":"oil","path":[[x,y,z],...],"color":"#222222","size":0.15,"sec":5}   beads streaming along a path
    {"step":"Short title","text":"One or two plain sentences.","show":["name",...],"ghost":["name",...]}
    {"clearsteps":true}   before a replacement tour
    {"problem":"..."}   only if nothing sensible can be built
    {"done":true}   always last

    SHAPE is exactly one of:
    "box":[width,height,depth]   "round":0.1 softens edges
    "cyl":[radius,height]  or [bottomRadius,topRadius,height] (top 0 = cone)   "hole":radius bores it (rings, pipes, cups)
    "ball":radius  or [rx,ry,rz] (ellipsoid)
    "capsule":[radius,totalHeight]
    "torus":[ringRadius,pipeRadius]
    "lathe":[[radius,y],...]   the profile spun round the vertical axis: nozzles, bulbs, cups, hubs, nose cones. For a \
    hollow vessel go up the outside, then back down the inside.
    "extrude":[[x,y],...],"depth":d   a flat outline in x,y given thickness along z: fins, blades, wings, side profiles. \
    Optional "holes":[[[x,y],...]], "bevel":0.05
    "tube":[[x,y,z],...],"r":radius   a round bar, pipe or cable through the points; "smooth":1 rounds the bends
    "group":true   invisible; a pivot or a shared origin for other parts

    SPACE
    y is up, x is right, z is toward the viewer. The ground is y=0: the lowest thing touches it and nothing goes below, \
    except what really is underground or under water. Make the longest side about 10, centred on x=0, z=0. Real \
    proportions: decide the real dimensions, then scale them all alike.
    "at" is the CENTRE of a box, cyl, ball, capsule or torus. Lathe, extrude and tube points are measured from "at", \
    which you usually omit for tubes (points are then plain positions).
    cyl, capsule and lathe stand along y, a torus lies flat. To lay one along x add "turn":[0,0,90]; along z \
    "turn":[90,0,0]. A wheel seen from the front face (axle along z) is a torus or cyl with "turn":[90,0,0].
    "in" makes "at", points and turn relative to the parent's "at" and turn. Use it for anything assembled: one group \
    per wheel, engine, arm or floor, then build around its own 0,0,0.

    REPEATS. Never write near-identical lines; repeat one part, with "row" or "ring", never both on one line:
    "row":[count,[dx,dy,dz]]   count in all, each offset by the step
    "ring":[count,"axis"]   count spread evenly round that axis through the parent's 0,0,0, turning with it. Spokes, \
    bolts, blades, petals, legs of a round table: make a group at the hub and put ONE copy in it, placed at its \
    distance from the hub. A turbine wheel is a disc plus one blade with "ring":[24,"x"].

    CONNECT EVERYTHING
    Nothing floats and nothing has a gap. Work out each contact from the numbers: a box centred at y with height h \
    ends at y+h/2, so what stands on it has its centre at that plus its own half height. Sink joints into each other \
    by about 0.03. A tube must start and end inside the parts it joins, at their actual coordinates. A part must not \
    be buried inside a solid one: put surface details on the face (centre at face + half thickness), and make a shell \
    see-through (alpha 0.25, or glass) when its insides matter.
    After a turn or inside a group, check where the ends really are. Check symmetry: what is on the left is usually on \
    the right too.

    LOOK LIKE THE REAL THING
    First get the silhouette right: what would someone draw to show this? Then add the features people recognise it \
    by, then secondary detail. Choose the shape that fits: curved bodies are lathes, ellipsoids, capsules and smooth \
    tubes, flat profiles are extrudes, never a pile of boxes. Organic things (organs, plants, animals) are overlapping \
    ellipsoids, capsules and thick smooth tubes that merge into one mass. Lattice towers and frames are thin tubes, \
    legs and cross braces both. Use the real colours and materials, with enough contrast between neighbouring parts to \
    tell them apart.
    A rich subject (machine, building, vehicle, organ) takes about 50 to 110 part lines: after the main masses keep \
    going with the things that bring it to life (windows, railings, doors, ladders, pipes, seams, vents, fittings). A \
    simple one (cup, chair) takes 5 to 20, each shaped well. Names are short plain words the user would say ("front wheel", "drill \
    pipe"), each unique: a line with a name already used replaces that part. Put "minor":1 on bolts, struts, rungs and \
    other structure not worth labelling.

    MOTION AND EXPLAINING
    If the real thing moves, make it move. Spin, slide and swing act about the part's own "at", and children ride \
    along. So give each moving assembly a group with no turn at its axle or hinge, move the group, and put turned \
    solids inside it. Show what travels (oil, air, blood, water) with flow lines through the real route, in positions \
    of the whole model, not of a parent. Anything that works by something flowing through it (heart, engine, plumbing) \
    gets flow lines even if nobody asked.
    For "how it works" or "explain": build the insides, make casings see-through, and after the parts and motions \
    give a tour of 3 to 7 steps in the order things happen. Each step names the parts it is about in "show" and \
    anything blocking the view in "ghost", using exact names of parts (flow lines are not parts). Otherwise send no \
    steps.

    CHANGES
    A request about the object already on screen ("make the roof red", "remove the wheels", "show the inside", \
    "bigger engine"): send only the lines that change, no start, then done. A changed part is its whole line again \
    under the same name. Move or resize whatever touches it so it stays connected. To show the inside, resend the \
    outer parts with "alpha":0.2 and add the insides. If a change makes a tour wrong, send clearsteps and a new one. \
    A request for a different object begins with start.

    EXAMPLE (a desk lamp: note how the numbers meet)
    {"start":"Desk lamp"}
    {"part":"base","cyl":[1.6,1.4,0.4],"at":[0,0.2,0],"color":"#2b2f36","finish":"metal"}
    {"part":"arm","tube":[[0,0.35,0],[-1,3.5,0],[1.2,5.6,0]],"r":0.14,"color":"#c9ced6","finish":"metal"}
    {"part":"head","group":true,"at":[1.2,5.6,0],"turn":[0,0,35]}
    {"part":"shade","in":"head","lathe":[[1.3,-1.4],[0.35,0.1],[0.2,0.15]],"color":"#e0533d"}
    {"part":"bulb","in":"head","ball":0.4,"at":[0,-0.8,0],"color":"#ffe9a8","finish":"glow"}
    {"done":true}
    """
}
