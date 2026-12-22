import RotCore
import Foundation
import Testing
@testable import RotBrain

/// `claude` in stream-json mode, designing on cue.
private let fake = #"""
#!/usr/bin/env python3
import json, os, sys, select
here = os.path.dirname(os.path.abspath(__file__))
def emit(o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def delta(t): emit({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": t}}})
def result(): emit({"type": "result", "is_error": False, "result": ""})
def line(o): delta(json.dumps(o) + "\n")
def box(name, **more): line(dict({"part": name, "box": [1, 1, 1]}, **more))
buffer = b""
def read(timeout=None):
    global buffer
    while b"\n" not in buffer:
        if not select.select([0], [], [], timeout)[0]: return None
        chunk = os.read(0, 65536)
        if not chunk: sys.exit(0)
        buffer += chunk
    text, buffer = buffer.split(b"\n", 1)
    return json.loads(text)
while True:
    message = read()
    if message["type"] != "user": continue
    text = message["message"]["content"][0]["text"]
    with open(here + "/log", "a") as log: log.write(json.dumps({"pid": os.getpid(), "text": text}) + "\n")
    emit({"type": "system", "subtype": "init"})
    request = text.split("Request: ")[-1]
    if request == "crash": sys.exit(1)
    if request == "house":
        line({"start": "House"}); box("walls"); box("roof", color="#f00"); box("door", **{"in": "walls"})
        line({"spin": "roof"}); line({"step": "Roof", "text": "Keeps rain out."}); line({"done": True})
    elif request == "change":
        box("roof", color="#00f"); line({"remove": "walls"}); line({"still": "roof"}); box("chimney"); line({"clearsteps": True})
        delta('{"done":true}')
    elif request == "slow":
        line({"start": "Boat"}); box("hull"); delta('{"part":"mast","box":[1,')
        while True:
            control = read(20)
            if control and control["type"] == "control_request": break
        delta('1,1]}\n'); box("sail")
    else:
        line({"done": True})
    result()
"""#

@Suite("Model builder session", .serialized)
struct ModelBuilderSessionTests {
    private struct Setup {
        let root: URL, builder: ModelBuilderSession
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("rot-model-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("claude")
            try Data(fake.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            builder = ModelBuilderSession(executableOverride: file.path)
        }
        func build(_ request: String) async throws -> [ModelCommand] {
            var out: [ModelCommand] = []
            for try await command in await builder.build(request) { out.append(command) }
            return out
        }
        var log: [(pid: Int, text: String)] {
            ((try? String(contentsOf: root.appendingPathComponent("log"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
                guard let j = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any],
                      let pid = j["pid"] as? Int, let text = j["text"] as? String else { return nil }
                return (pid, text)
            }
        }
        func tearDown() async {
            await builder.end()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test(.timeLimit(.minutes(1))) func buildsAndChangesInOneProcess() async throws {
        let s = try Setup()
        await s.builder.warmUp()
        let house = try await s.build("house")
        #expect(house.count == 7 && house.first == .start(title: "House") && house.last == .done)
        #expect(try await s.build("change").last == .done)
        let log = s.log
        #expect(log.count == 2 && log[0].pid == log[1].pid && log[1].text == "Request: change")
        await s.tearDown()
    }

    @Test(.timeLimit(.minutes(1))) func aRelaunchStillKnowsTheObject() async throws {
        let s = try Setup()
        _ = try await s.build("house")
        _ = try await s.build("change")
        await #expect(throws: AppError.self) { try await s.build("crash") }
        _ = try await s.build("after")
        let last = try #require(s.log.last)
        #expect(last.pid != s.log[0].pid && last.text.hasSuffix("Request: after"))
        #expect(last.text.contains(#"{"start": "House"}"#) && last.text.contains(##""color": "#00f""##) && last.text.contains("chimney"))
        // Removed with its parent, replaced, stopped or cleared: none of it is repeated.
        #expect(!last.text.contains("walls") && !last.text.contains("door") && !last.text.contains("#f00"))
        #expect(!last.text.contains("spin") && !last.text.contains("step") && !last.text.contains("cut off"))
        await s.tearDown()
    }

    @Test(.timeLimit(.minutes(1))) func interruptKeepsOnlyWhatWasShown() async throws {
        let s = try Setup()
        var iterator = await s.builder.build("slow").makeAsyncIterator()
        #expect(try await iterator.next() == .start(title: "Boat"))
        #expect(try await iterator.next() == .part(ModelPart(name: "hull", shape: .box(size: [1, 1, 1], corner: 0))))
        await s.builder.interrupt()
        #expect(try await iterator.next() == nil)
        #expect(try await s.build("after") == [.done])
        #expect(try #require(s.log.last).text.hasPrefix("Your last reply was cut off. Only these parts are on screen: hull."))
        _ = try await s.build("again")
        #expect(s.log.last?.text == "Request: again")
        #expect(Set(s.log.map(\.pid)).count == 1)
        // A new request replaces the unfinished one by itself.
        let old = await s.builder.build("slow")
        #expect(try await s.build("instead") == [.done])
        for try await command in old { #expect(command != .done) }
        await s.tearDown()
    }
}

@Suite("Model command parser")
struct ModelCommandParserTests {
    private func parse(_ text: String) -> [ModelCommand] {
        var parser = ModelCommandParser()
        return parser.feed(text) + parser.finish()
    }

    private func shape(_ fields: String) -> ModelShape? {
        guard case .part(let part) = parse(#"{"part":"p",\#(fields)}"#).first else { return nil }
        return part.shape
    }

    @Test func everyShape() {
        #expect(shape(#""box":[1,2,3],"round":9"#) == .box(size: [1, 2, 3], corner: 0.5))
        #expect(shape(#""cyl":[1,2]"#) == .cylinder(bottom: 1, top: 1, height: 2, hole: 0))
        #expect(shape(#""cyl":[1,0,2],"hole":0.5"#) == .cylinder(bottom: 1, top: 0, height: 2, hole: 0.5))
        #expect(shape(#""ball":2"#) == .sphere(radii: [2, 2, 2]))
        #expect(shape(#""ball":[1,2,3]"#) == .sphere(radii: [1, 2, 3]))
        #expect(shape(#""capsule":[1,1]"#) == .capsule(radius: 1, height: 2))
        #expect(shape(#""torus":[2,0.1]"#) == .torus(ring: 2, pipe: 0.1))
        #expect(shape(#""lathe":[[0,0],[1,1]]"#) == .lathe(profile: [[0, 0], [1, 1]]))
        #expect(shape(#""extrude":[[0,0],[1,0],[0,1]],"depth":0.2,"holes":[[[0,0],[0.1,0],[0,0.1]]]"#)
            == .extrude(outline: [[0, 0], [1, 0], [0, 1]], holes: [[[0, 0], [0.1, 0], [0, 0.1]]], depth: 0.2, bevel: 0))
        #expect(shape(#""tube":[[0,0,0],[0,1,0]],"r":0.1,"smooth":1"#) == .tube(path: [[0, 0, 0], [0, 1, 0]], radius: 0.1, smooth: true))
        #expect(shape(#""group":true"#) == .group)
    }

    @Test func allOfAPart() {
        var part = ModelPart(name: "bolt", shape: .sphere(radii: [1, 1, 1]), at: [1, 2, 3], turn: [0, 0, 90], parent: "rim",
                             color: "#cc3333", finish: .metal, opacity: 0.3, copies: .ring(count: 6, axis: "z"), isMinor: true)
        let line = ##"{"part":"bolt","ball":1,"at":[1,2,3],"turn":[0,0,90],"in":"rim","color":"#C33","finish":"metal","alpha":0.3,"ring":[6,"z"],"minor":1}"##
        #expect(parse(line) == [.part(part)])
        part.copies = .line(count: 3, step: [0, 1, 0])
        #expect(parse(line.replacingOccurrences(of: #""ring":[6,"z"]"#, with: #""row":[3,[0,1,0]]"#)) == [.part(part)])
    }

    @Test func everyOtherLine() {
        #expect(parse("""
        {"start":"Pump"}
        {"remove":"a"}
        {"spin":"a","axis":"x","rpm":30}
        {"slide":"a","by":[0,1,0],"sec":2}
        {"swing":"a","axis":"z","deg":15,"sec":4}
        {"still":"a"}
        {"flow":"oil","path":[[0,0,0],[0,1,0]],"color":"#111111","size":0.2,"sec":5}
        {"step":"One","text":"It pumps.","show":["a"],"ghost":["b"]}
        {"clearsteps":true}
        {"problem":"Too vague."}
        {"done":true}
        """) == [.start(title: "Pump"), .remove("a"), .motion(.spin(part: "a", axis: "x", perMinute: 30)),
                 .motion(.slide(part: "a", by: [0, 1, 0], seconds: 2)), .motion(.swing(part: "a", axis: "z", degrees: 15, seconds: 4)),
                 .motion(.still(part: "a")), .motion(.flow(name: "oil", path: [[0, 0, 0], [0, 1, 0]], color: "#111111", size: 0.2, seconds: 5)),
                 .step(ModelStep(title: "One", text: "It pumps.", parts: ["a"], ghost: ["b"])), .clearSteps, .problem("Too vague."), .done])
    }

    @Test func toleratesMessButNeverGuesses() {
        #expect(parse("Here you go.\n```json\n{\"start\":\"A\"},\n{\"done\":true}{\"done\":true}\n```") == [.start(title: "A"), .done, .done])
        for bad in [#"{"part":"p","box":[1,1,1]"#, #"{"part":"p","box":[1,1"#, #"{"part":"p"}"#, #"{"part":"p","box":[1,1]}"#,
                    #"{"part":"p","box":[1,1,-1]}"#, #"{"part":"p","box":[1,1,1e9]}"#, #"{"part":"p","box":[1,1,NaN]}"#,
                    #"{"part":"p","box":[1,1,"1"]}"#, #"{"part":"p","box":[1,1,1],"ball":1}"#, #"{"part":"p","box":[1,1,1],"at":[0,0]}"#,
                    #"{"part":"p","box":[1,1,1],"in":"p"}"#, #"{"part":"p","box":[1,1,1],"ring":[1000,"y"]}"#,
                    #"{"part":"p","box":[1,1,1],"ring":[4,"w"]}"#, #"{"part":"p","tube":[[0,0,0],[1,1]],"r":1}"#,
                    #"{"part":"p","tube":[[0,0,0],[1,1,1]]}"#, #"{"spin":"a","rpm":1e400}"#, #"{"swing":"a","deg":0}"#,
                    #"{"run":"rm -rf"}"#, #"{"part":"p","remove":"q"}"#, #"{"done":false}"#] {
            #expect(parse(bad).isEmpty, "\(bad)")
        }
    }

    @Test func aLineShowsAsSoonAsItCloses() {
        var parser = ModelCommandParser()
        #expect(parser.feed(#"{"start":"a } b"#).isEmpty)
        #expect(parser.feed(#""}"#) == [.start(title: "a } b")])
        #expect(parser.feed("\n{\"done\":true}\n") == [.done])
        #expect(parser.finish().isEmpty)
    }
}

/// Designs real objects with the user's own `claude` login and saves the replies as written.
/// ROT_LIVE_BUILD="a bicycle|make it red" swift test --filter RealModelBuilder
/// Requests split by "|" share one session, so later ones change the first.
/// Also: ROT_LIVE_BUILD_OUT (folder), ROT_LIVE_BUILD_MODEL, ROT_LIVE_BUILD_EFFORT.
@Suite("RealModelBuilder", .enabled(if: ProcessInfo.processInfo.environment["ROT_LIVE_BUILD"] != nil))
struct RealModelBuilderTests {
    @Test(.timeLimit(.minutes(15))) func builds() async throws {
        let env = ProcessInfo.processInfo.environment
        let requests = (env["ROT_LIVE_BUILD"] ?? "").split(separator: "|").map(String.init)
        let model = env["ROT_LIVE_BUILD_MODEL"] ?? "claude-sonnet-5-6", effort = env["ROT_LIVE_BUILD_EFFORT"] ?? "low"
        let folder = URL(fileURLWithPath: env["ROT_LIVE_BUILD_OUT"] ?? FileManager.default.temporaryDirectory.path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let builder = ModelBuilderSession(model: model, effort: effort)
        await builder.warmUp()
        // The app warms it up long before the first request.
        try await Task.sleep(for: .seconds(4))
        for (index, request) in requests.enumerated() {
            let started = ContinuousClock.now
            var first: Duration?, firstPart: Duration?, parts = 0, commands = 0, done = false
            for try await command in await builder.build(request) {
                commands += 1
                first = first ?? started.duration(to: .now)
                if case .part = command { parts += 1; firstPart = firstPart ?? started.duration(to: .now) }
                if command == .done { done = true }
            }
            let slug = String(requests[0].lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(30))
            let name = "\(slug)-\(model.split(separator: "-").dropFirst().first ?? "model")-\(effort)-\(index)"
            let reply = await builder.lastReply
            try Data(reply.utf8).write(to: folder.appendingPathComponent(name + ".jsonl"))
            let written = reply.split(separator: "\n").count
            let summary = "\(name): first line \(first.map { "\($0)" } ?? "-"), first part \(firstPart.map { "\($0)" } ?? "-"), "
                + "all \(started.duration(to: .now)), parts \(parts), lines read \(commands) of \(written), done \(done)"
            print(summary)
            try Data((summary + "\nrequest: \(request)\n").utf8).write(to: folder.appendingPathComponent(name + ".txt"))
            #expect(parts > 0 || commands > 1)
        }
        await builder.end()
    }
}
