import RotCore
import Foundation
import Testing
@testable import RotBrain

/// `claude` in stream-json mode, played by a script.
private let fake = #"""
#!/usr/bin/env python3
import json, os, sys, time, select
here = os.path.dirname(os.path.abspath(__file__))
def emit(o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def delta(t): emit({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": t}}})
def say(t): delta(json.dumps({"do": "say", "text": t}) + "\n")
def result(error=None): emit({"type": "result", "is_error": error is not None, "result": error or ""})
seen = []
buffer = b""
def read(timeout=None):
    global buffer
    while b"\n" not in buffer:
        if not select.select([0], [], [], timeout)[0]: return None
        chunk = os.read(0, 65536)
        if not chunk: sys.exit(0)
        buffer += chunk
    line, buffer = buffer.split(b"\n", 1)
    return json.loads(line)
while True:
    message = read()
    if message["type"] != "user": continue
    content = message["message"]["content"]
    text = content[0]["text"]
    seen.append(text)
    with open(here + "/log", "a") as log: log.write(json.dumps({"pid": os.getpid(), "text": text, "pictures": len(content) - 1}) + "\n")
    emit({"type": "system", "subtype": "init"})
    if "crash" in text and not os.path.exists(here + "/crashed"):
        open(here + "/crashed", "w").close(); sys.exit(1)
    if "limit" in text: result("You have hit your session limit"); continue
    if "slow" in text:
        say("first")
        while True:
            control = read(20)
            if control and control["type"] == "control_request": break
        emit({"type": "control_response", "response": {"subtype": "success"}})
        say("leftover")
        result("interrupted")
        continue
    if "gated" in text:
        say("early")
        while not os.path.exists(here + "/go"): time.sleep(0.01)
        delta('{"do":"done"}'); result(); continue
    say("turn %d" % len(seen))
    delta('{"do":"do'); delta('ne"}')
    result()
"""#

@Suite("Live model session", .serialized)
struct LiveModelSessionTests {
    private struct Setup {
        let root: URL, session: LiveModelSession
        init(pictureLimit: Int = 25) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("rot-live-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("claude")
            try Data(fake.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            session = LiveModelSession(executableOverride: file.path, pictureLimit: pictureLimit)
        }
        func ask(_ text: String, jpeg: Data? = nil) async throws -> [LiveCommand] {
            var out: [LiveCommand] = []
            for try await command in await session.send(.init(text: text, jpeg: jpeg)) { out.append(command) }
            return out
        }
        var log: [(pid: Int, text: String, pictures: Int)] {
            ((try? String(contentsOf: root.appendingPathComponent("log"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
                guard let j = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any],
                      let pid = j["pid"] as? Int, let text = j["text"] as? String, let pictures = j["pictures"] as? Int else { return nil }
                return (pid, text, pictures)
            }
        }
        func tearDown() async {
            await session.end()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func say(_ text: String) -> LiveCommand { .say(text, LiveTextStyle()) }

    @Test(.timeLimit(.minutes(1))) func commandsArriveBeforeTheReplyEnds() async throws {
        let s = try Setup()
        var iterator = await s.session.send(.init(text: "gated")).makeAsyncIterator()
        #expect(try await iterator.next() == Self.say("early"))
        try Data().write(to: s.root.appendingPathComponent("go"))
        #expect(try await iterator.next() == .done)
        #expect(try await iterator.next() == nil)
        await s.tearDown()
    }

    @Test(.timeLimit(.minutes(1))) func oneProcessRemembers() async throws {
        let s = try Setup()
        await s.session.warmUp()
        #expect(try await s.ask("User: one") == [Self.say("turn 1"), .done])
        #expect(try await s.ask("User: two", jpeg: Data([1])) == [Self.say("turn 2"), .done])
        let log = s.log
        #expect(log.count == 2 && log[0].pid == log[1].pid && log[1].text == "User: two" && log[1].pictures == 1)
        await s.tearDown()
    }

    @Test(.timeLimit(.minutes(1))) func interruptLeavesNothingBehind() async throws {
        let s = try Setup()
        var iterator = await s.session.send(.init(text: "slow")).makeAsyncIterator()
        #expect(try await iterator.next() == Self.say("first"))
        await s.session.interrupt()
        #expect(try await iterator.next() == nil)
        #expect(try await s.ask("User: next") == [Self.say("turn 2"), .done])
        // A new question stops the one under way by itself, even before the CLI has taken it up.
        let old = await s.session.send(.init(text: "slow"))
        #expect(try await s.ask("User: instead") == [Self.say("turn 4"), .done])
        for try await command in old { #expect(command == Self.say("first")) }
        #expect(Set(s.log.map(\.pid)).count == 1)
        await s.tearDown()
    }

    @Test(.timeLimit(.minutes(1))) func aCrashRelaunchesOnceWithARecap() async throws {
        let s = try Setup()
        _ = try await s.ask("User: remember teal\nControls: e1 Save")
        #expect(try await s.ask("User: crash") == [Self.say("turn 1"), .done])
        let log = s.log
        #expect(log.count == 3 && log[0].pid != log[2].pid)
        #expect(log[2].text.contains("User: remember teal\nYou: ") && !log[2].text.contains("e1 Save") && log[2].text.hasSuffix("User: crash"))
        await s.tearDown()
    }

    @Test(.timeLimit(.minutes(1))) func picturesAreRecycled() async throws {
        let s = try Setup(pictureLimit: 2)
        for n in 1...3 { _ = try await s.ask("User: \(n)", jpeg: Data([1])) }
        let log = s.log
        #expect(log[0].pid == log[1].pid && log[1].pid != log[2].pid && log[2].text.contains("User: 2"))
        await s.tearDown()
    }

    @Test(.timeLimit(.minutes(1))) func aUsageLimitSaysSo() async throws {
        let s = try Setup()
        let error = await #expect(throws: AppError.self) { try await s.ask("limit") }
        #expect(error?.code == .providerRateLimited)
        #expect(try await s.ask("User: again") == [Self.say("turn 1"), .done])
        await s.tearDown()
    }

    private func parse(_ text: String) -> [LiveCommand] {
        var parser = LiveCommandParser()
        return parser.feed(text) + parser.finish()
    }

    @Test func parserToleratesMess() {
        #expect(parse("```json\n\nSure thing.\n{\"do\":\"say\",\"text\":\"Hi\",\"scale\":2,\"color\":\"red\"},\n```") == [.say("Hi", .init(scale: 2, color: "red"))])
        #expect(parse("Just words.\nMore words.") == [Self.say("Just words. More words.")])
        #expect(parse(#"{"do":"clear"}{"do":"done"}"#) == [.clear, .done])
        #expect(parse(#"{"do":"say","text":"cut""#) == [Self.say("cut")])
        #expect(parse(#"{"do":"note","text":"n","at":[1,2]"#) == [.note("n", at: [1, 2])])
        #expect(parse(#"{"do":"box","rect":[1,2,3,4],"label":"b""#) == [.mark(.box, at: nil, rect: [1, 2, 3, 4], to: nil, points: nil, label: "b")])
        #expect(parse("{\"do\":\"ignore\"}\n{\"do\":\"model3d\",\"prompt\":\"a cup\"}") == [.ignore, .model3D("a cup")])
        #expect(parse(#"{"do":"point"}"#).isEmpty)
    }

    @Test func parserReadsModelViews() {
        #expect(parse(#"{"do":"model3d_view","focus":["drill bit","derrick"]}"#) == [.modelView(.focus(["drill bit", "derrick"]))])
        #expect(parse(#"{"do":"model3d_view","focus":[]}"#) == [.modelView(.focus([]))])
        let lines = ["\"next\"", "\"back\"", "3", "\"2\"", "\"close\""].map { "{\"do\":\"model3d_view\",\"to\":\($0)}" }
        #expect(parse(lines.joined(separator: "\n")) == [.modelView(.nextStep), .modelView(.previousStep), .modelView(.step(2)),
                                                        .modelView(.step(1)), .modelView(.close)])
        #expect(parse("{\"do\":\"model3d_view\"}\n{\"do\":\"model3d_view\",\"to\":1.5}\n{\"do\":\"model3d_view\",\"to\":1e99}").isEmpty)
        #expect(parse(#"{"do":"model3d_view","to":"next""#).isEmpty)
    }

    @Test func parserIsStrictAboutSteps() {
        #expect(parse(#"{"do":"step","action":"press","ref":"e1""#).isEmpty)
        #expect(parse(#"{"do":"step","action":"shell","text":"rm"}"#).isEmpty)
        #expect(parse(#"{"do":"step","intent":"no action"}"#).isEmpty)
        #expect(parse(#"{"do":"step","action":"type","text":"a}{b","needs_confirmation":true}"#)
            == [.step(["action": .string("type"), "text": .string("a}{b"), "needs_confirmation": .bool(true)])])
    }
}

@Test func theLastCommandNeedsNoLineEnd() {
    var parser = LiveCommandParser()
    #expect(parser.feed(#"{"do":"say","text":"a } b"#).isEmpty)
    #expect(parser.feed(#""}"#) == [.say("a } b", LiveTextStyle())])
    #expect(parser.feed("\n{\"do\":\"done\"}") == [.done])
    #expect(parser.finish().isEmpty)
}
