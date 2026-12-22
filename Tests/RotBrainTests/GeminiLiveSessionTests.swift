import Foundation
import Network
import RotCore
import Testing
@testable import RotBrain

/// Google's side of the Live API on this Mac: a real WebSocket server that follows a script.
private final class FakeGoogle: @unchecked Sendable {
    typealias Reply = @Sendable (_ google: FakeGoogle, _ text: String, _ number: Int) -> Void
    private let queue = DispatchQueue(label: "fake-google")
    private let listener: NWListener
    private let lock = NSLock()
    private var open: NWConnection?
    private var messages: [[String: Any]] = []
    private final class Keys: @unchecked Sendable { let lock = NSLock(); var all: [String] = [] }
    private let keys = Keys()
    private var questions = 0
    private let refuses: String?
    private let reply: Reply

    init(refuses: String? = nil, reply: @escaping Reply) throws {
        self.refuses = refuses
        self.reply = reply
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        options.maximumMessageSize = 16_777_216
        // Before the options are handed over, because they are copied then.
        options.setClientRequestHandler(queue) { [keys] _, headers in
            let key = headers.first { $0.name.lowercased() == "x-goog-api-key" }?.value ?? ""
            keys.lock.withLock { keys.all.append(key) }
            return .init(status: .accept, subprotocol: nil)
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.open = connection }
            connection.start(queue: self.queue)
            self.listen(connection)
        }
    }

    func start() async throws -> URL {
        await withCheckedContinuation { done in
            listener.stateUpdateHandler = { if case .ready = $0 { done.resume() } }
            listener.start(queue: queue)
        }
        return URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)/live")!
    }

    func stop() { listener.cancel(); lock.withLock { open }?.cancel() }

    var seen: [[String: Any]] { lock.withLock { messages } }
    var usedKeys: [String] { keys.lock.withLock { keys.all } }
    func all(_ kind: String) -> [[String: Any]] { seen.compactMap { $0[kind] as? [String: Any] } }

    private func listen(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            if let data, let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { self.got(message) }
            self.listen(connection)
        }
    }

    private func got(_ message: [String: Any]) {
        lock.withLock { messages.append(message) }
        if message["setup"] != nil {
            if let refuses { return hangUp(.protocolCode(.policyViolation), refuses) }
            send(["setupComplete": [String: Any]()])
        } else if let content = message["clientContent"] as? [String: Any],
                  let turn = (content["turns"] as? [[String: Any]])?.first, let text = (turn["parts"] as? [[String: Any]])?.first?["text"] as? String {
            let number = lock.withLock { questions += 1; return questions }
            reply(self, text, number)
        }
    }

    func send(_ message: [String: Any]) {
        let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        lock.withLock { open }?.send(content: try! JSONSerialization.data(withJSONObject: message), contentContext: context, completion: .idempotent)
    }

    func say(_ words: String, _ samples: Int = 240) {
        send(["serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000",
            "data": Data(repeating: 0, count: samples * 2).base64EncodedString()]]]], "outputTranscription": ["text": words]]])
    }

    func call(_ arguments: [String: Any]) { send(["toolCall": ["functionCalls": [["id": "c1", "name": "screen", "args": arguments]]]]) }
    func finish() { send(["serverContent": ["turnComplete": true, "interactionStatus": "IDLE"]]) }

    func hangUp(_ code: NWProtocolWebSocket.CloseCode, _ reason: String) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = code
        let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
        lock.withLock { open }?.send(content: Data(reason.utf8), contentContext: context, completion: .idempotent)
    }
}

@Suite("Gemini Live", .timeLimit(.minutes(1)))
struct GeminiLiveSessionTests {
    private func run(_ google: FakeGoogle, key: String? = "test-key", silence: Duration = .seconds(10),
                     _ body: (GeminiLiveSession) async throws -> Void) async throws {
        let session = GeminiLiveSession(key: { key }, endpoint: try await google.start(), silenceLimit: silence)
        try await body(session)
        await session.end()
        google.stop()
    }

    private func collect(_ stream: AsyncThrowingStream<LiveCommand, any Error>) async throws -> [LiveCommand] {
        var all: [LiveCommand] = []
        for try await command in stream { all.append(command) }
        return all
    }

    private func words(_ commands: [LiveCommand]) -> String {
        commands.map { if case .speech(let speech) = $0 { speech.text } else { "" } }.joined()
    }

    @Test func speaksMarksAndRemembersOnOneConnection() async throws {
        let google = try FakeGoogle { google, _, number in
            google.say("It's up ")
            google.say("here.")
            if number == 1 { google.call(["do": "circle", "x": 100, "y": 200, "x2": 300, "y2": 400, "label": "Save"]) }
            google.finish()
        }
        try await run(google) { session in
            let first = try await self.collect(await session.send(.init(text: "User: where is save", jpeg: Data([1, 2, 3]))))
            #expect(self.words(first) == "It's up here.")
            #expect(first.contains(.mark(.circle, at: nil, rect: [100, 200, 300, 400], to: nil, points: nil, label: "Save")))
            #expect(first.last == .speech(LiveSpeech(isLast: true)))
            let sound = first.reduce(0) { if case .speech(let speech) = $1 { $0 + speech.audio.count } else { $0 } }
            #expect(sound == 960)
            _ = try await self.collect(await session.send(.init(text: "User: thanks")))
        }
        // The key travels in a header, and one connection serves both questions.
        #expect(google.usedKeys == ["test-key"])
        let setup = try #require(google.all("setup").first)
        #expect(setup["model"] as? String == "models/gemini-live-1")
        #expect(!String(describing: google.seen).contains("test-key"))
        #expect(google.all("realtimeInput").count == 1)
        let asked = google.all("clientContent").map { String(describing: $0) }
        #expect(asked.count == 2 && !asked[1].contains("Earlier in this session"))
        let answer = try #require((google.all("toolResponse").first?["functionResponses"] as? [[String: Any]])?.first)
        #expect(answer["id"] as? String == "c1" && answer["scheduling"] as? String == "SILENT")
    }

    @Test func whatIsLeftOfAnInterruptedReplyIsDropped() async throws {
        let google = try FakeGoogle { google, _, number in
            if number == 1 { return google.say("Once upon a time") }
            // What Gemini had already written, then the end of the old reply, then the new one.
            google.say("LEFTOVER")
            google.call(["do": "step", "action": "click", "x": 1, "y": 1])
            google.send(["serverContent": ["interrupted": true]])
            google.finish()
            google.say("New answer")
            google.finish()
        }
        try await run(google) { session in
            for try await command in await session.send(.init(text: "User: tell me a story")) {
                if case .speech = command { break }
            }
            await session.interrupt()
            let second = try await self.collect(await session.send(.init(text: "User: stop, what time is it")))
            #expect(self.words(second) == "New answer")
            #expect(!second.contains { if case .step = $0 { true } else { false } })
        }
    }

    @Test func reconnectsAfterGoogleHangsUpAndRecapsWhatWasSaid() async throws {
        let google = try FakeGoogle { google, _, number in
            google.say("Answer \(number)")
            google.finish()
            // What Google does to an idle session.
            if number == 1 { google.hangUp(.protocolCode(.policyViolation), "Session closed due to client inactivity.") }
        }
        try await run(google) { session in
            _ = try await self.collect(await session.send(.init(text: "User: my name is Sam")))
            try await Task.sleep(for: .milliseconds(150))
            let second = try await self.collect(await session.send(.init(text: "User: who am I")))
            #expect(self.words(second) == "Answer 2")
        }
        #expect(google.usedKeys.count == 2)
        #expect(String(describing: google.all("clientContent").last).contains("my name is Sam"))
    }

    @Test func aStepIsNeverAskedForTwice() async throws {
        let google = try FakeGoogle { google, _, _ in
            google.call(["do": "step", "action": "click", "ref": "e1", "intent": "Press Send"])
            google.hangUp(.protocolCode(.internalServerError), "backend error")
        }
        try await run(google) { session in
            var steps = 0
            await #expect(throws: AppError.self) {
                for try await command in await session.send(.init(text: "User: send it")) {
                    if case .step = command { steps += 1 }
                }
            }
            #expect(steps == 1)
        }
        #expect(google.all("clientContent").count == 1)
    }

    @Test func saysWhenTheKeyIsMissingOrRefused() async throws {
        let refusing = try FakeGoogle(refuses: "API key not valid. Please pass a valid API key.") { _, _, _ in }
        try await run(refusing) { session in
            let error = await #expect(throws: AppError.self) { try await self.collect(await session.send(.init(text: "User: hi"))) }
            #expect(error?.code == .providerAuthFailed)
        }
        let silent = try FakeGoogle { _, _, _ in }
        try await run(silent, key: nil) { session in
            let error = await #expect(throws: AppError.self) { try await self.collect(await session.send(.init(text: "User: hi"))) }
            #expect(error?.code == .noProviderConfigured)
        }
        #expect(silent.usedKeys.isEmpty)
    }

    @Test func givesUpOnSilence() async throws {
        let google = try FakeGoogle { _, _, _ in }
        try await run(google, silence: .milliseconds(300)) { session in
            let error = await #expect(throws: AppError.self) { try await self.collect(await session.send(.init(text: "User: hi"))) }
            #expect(error?.code == .timeout)
        }
    }

    @Test func plainFieldsBecomeTheSameCommands() {
        #expect(GeminiLiveSession.command(["do": "step", "action": "click", "x": 5, "y": 6, "needs_confirmation": true])
            == .step(["action": .string("click"), "coord": .array([.double(5), .double(6)]), "needs_confirmation": .bool(true)]))
        #expect(GeminiLiveSession.command(["do": "arrow", "x": 1, "y": 2, "x2": 3, "y2": 4])
            == .mark(.arrow, at: [1, 2], rect: nil, to: [3, 4], points: nil, label: nil))
        #expect(GeminiLiveSession.command(["do": "stroke", "points": [["x": 1, "y": 2], ["x": 3, "y": 4]]])
            == .mark(.stroke, at: nil, rect: nil, to: nil, points: [[1, 2], [3, 4]], label: nil))
        #expect(GeminiLiveSession.command(["do": "model3d", "prompt": "a bike"]) == .model3D("a bike"))
        #expect(GeminiLiveSession.command(["do": "step", "action": "format_disk"]) == nil)
        #expect(GeminiLiveSession.command([:]) == nil)
    }
}

/// A provider that answers with fixed text and keeps the questions.
private final class Scripted: BrainProviderClient, @unchecked Sendable {
    let provider = ProviderKind.codexCLI, defaultCoordFormat = CoordFormat.xy1000
    private let lock = NSLock()
    private var asked: [String] = []
    var questions: [String] { lock.withLock { asked } }
    func stream(_ request: BrainProviderRequest, apiKey: String?) -> AsyncThrowingStream<BrainStreamChunk, Error> {
        let number = lock.withLock { asked.append(request.messages[0].text); return asked.count }
        return AsyncThrowingStream { output in
            output.yield(.textDelta("{\"do\":\"say\",\"text\":\"Reply \(number)\"}\n{\"do\":\"done\"}"))
            output.finish()
        }
    }
}

@Suite("Relay session")
struct RelayLineSessionTests {
    @Test func carriesTheConversationWithEachQuestion() async throws {
        let client = Scripted()
        let session = RelayLineSession<LiveDialect>(client: client, model: "m", instructions: "i", maxTokens: 100, silenceLimit: 5)
        #expect(session.usesGrid)
        var replies: [LiveCommand] = []
        for text in ["User: one", "User: two"] {
            for try await command in await session.send(.init(text: text)) { replies.append(command) }
        }
        #expect(replies == [.say("Reply 1", .init()), .done, .say("Reply 2", .init()), .done])
        #expect(client.questions[1].contains("User: one") && client.questions[1].hasSuffix("User: two"))
        await session.end()
    }

    @Test func theInstructionsNameTheRightUnits() {
        #expect(LiveModelSession.instructions.contains("Coordinates are pixels of the attached picture, origin top-left."))
        #expect(LiveModelSession.instructions.contains("Never enter passwords"))
        #expect(GeminiLiveSession.instructions.contains("Never enter passwords"))
    }
}
