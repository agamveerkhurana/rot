import Foundation
import RotCore

/// A live session over Google's Gemini Live API. Gemini answers in its own voice, and does things on screen by calling
/// one function. The user's speech is still turned into words on this Mac, so only words and pictures are sent.
public actor GeminiLiveSession: LiveModelStreaming {
    public static let model = "gemini-live-1"
    public static let service = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!

    public nonisolated var usesGrid: Bool { true }

    private final class Turn {
        let id: Int
        let turn: LiveModelTurn
        let output: AsyncThrowingStream<LiveCommand, any Error>.Continuation
        var sent = false, retried = false, heard = false, spoke = false
        var reply = ""
        init(id: Int, turn: LiveModelTurn, output: AsyncThrowingStream<LiveCommand, any Error>.Continuation) {
            (self.id, self.turn, self.output) = (id, turn, output)
        }
    }

    private let key: @Sendable () async throws -> String?
    private let endpoint: URL
    private let session: URLSession
    private let silenceLimit: Duration

    private var socket: URLSessionWebSocketTask?
    private var connecting: Task<URLSessionWebSocketTask, any Error>?
    private var dialect = LiveDialect()
    private var current: Turn?
    private var delivery: Task<Void, Never>?
    private var serial = 0
    /// The next message is the first on this connection, so Gemini needs to be told what was said before.
    private var fresh = true
    /// Gemini is still busy with a reply, wanted or not.
    private var generating = false
    /// Replies that were cut short and whose end has not arrived yet. Until it does, everything belongs to them.
    private var stale = 0
    /// Google is about to close this connection.
    private var retiring = false
    private var heardAt = ContinuousClock.now

    public init(key: @escaping @Sendable () async throws -> String?, endpoint: URL = GeminiLiveSession.service,
                session: URLSession = URLSession(configuration: .ephemeral), silenceLimit: Duration = .seconds(30)) {
        self.key = key
        self.endpoint = endpoint
        self.session = session
        self.silenceLimit = silenceLimit
    }

    public func warmUp() async { _ = try? await connection() }

    public func send(_ turn: LiveModelTurn) -> AsyncThrowingStream<LiveCommand, any Error> {
        interrupt()
        serial += 1
        let id = serial, previous = delivery
        let (stream, output) = AsyncThrowingStream<LiveCommand, any Error>.makeStream()
        current = Turn(id: id, turn: turn, output: output)
        output.onTermination = { [weak self] in
            guard case .cancelled = $0 else { return }
            Task { await self?.interrupt(only: id) }
        }
        delivery = Task {
            await previous?.value
            await self.deliver(id)
        }
        return stream
    }

    /// Whatever still arrives for this reply is ignored. The next question makes Gemini stop.
    public func interrupt() { close(complete: false) }

    private func interrupt(only id: Int) { if current?.id == id { interrupt() } }

    public func end() {
        interrupt()
        dialect = LiveDialect()
        disconnect()
    }

    // MARK: - Connection

    private func disconnect() {
        connecting?.cancel()
        connecting = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        (generating, stale, retiring, fresh) = (false, 0, false, true)
    }

    private func connection() async throws -> URLSessionWebSocketTask {
        if retiring { disconnect() }
        if let socket { return socket }
        if let connecting { return try await connecting.value }
        let task = Task { try await self.connect() }
        connecting = task
        defer { if connecting == task { connecting = nil } }
        return try await task.value
    }

    private func connect() async throws -> URLSessionWebSocketTask {
        guard let key = try await key()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw AppError(code: .noProviderConfigured, userMessage: "Gemini Live needs a Google API key.",
                           suggestedAction: "Add it in Settings → Models & Keys.")
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        // In a header, so the key never ends up in a log of addresses.
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 16_777_216
        socket.resume()
        let limit = Task { try await Task.sleep(for: .seconds(15)); socket.cancel(with: .goingAway, reason: nil) }
        defer { limit.cancel() }
        do {
            try await Self.write(["setup": Self.setup], to: socket)
            while try await Self.read(socket)["setupComplete"] == nil {}
            try Task.checkCancellation()
        } catch {
            socket.cancel(with: .goingAway, reason: nil)
            throw Self.failure(error, socket)
        }
        self.socket = socket
        (generating, stale, retiring, fresh) = (false, 0, false, true)
        Task { [weak self] in
            do { while true { await self?.handle(try await Self.read(socket), from: socket) } } catch { await self?.lost(socket, error) }
        }
        return socket
    }

    static var setup: [String: Any] {
        [
            "model": "models/\(model)",
            "generationConfig": ["responseModalities": ["AUDIO"], "mediaResolution": "MEDIA_RESOLUTION_HIGH"],
            "systemInstruction": ["parts": [["text": instructions]]],
            "tools": [["functionDeclarations": [function]]],
            "outputAudioTranscription": [String: Any](),
            // Without this a session with pictures ends after two minutes.
            "contextWindowCompression": ["slidingWindow": [String: Any]()]
        ]
    }

    private static func write(_ message: [String: Any], to socket: URLSessionWebSocketTask) async throws {
        try await socket.send(.string(String(decoding: JSONSerialization.data(withJSONObject: message), as: UTF8.self)))
    }

    private static func read(_ socket: URLSessionWebSocketTask) async throws -> [String: Any] {
        let data = switch try await socket.receive() {
        case .data(let data): data
        case .string(let text): Data(text.utf8)
        @unknown default: Data()
        }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    /// Google explains itself in the closing message.
    private static func failure(_ error: any Error, _ socket: URLSessionWebSocketTask) -> any Error {
        if error is CancellationError || error is AppError { return error }
        let reason = socket.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let status = (socket.response as? HTTPURLResponse)?.statusCode ?? 0
        let detail = "http=\(status) close=\(socket.closeCode.rawValue) \(reason)"
        if [401, 403].contains(status) || reason.localizedCaseInsensitiveContains("api key") {
            return AppError(code: .providerAuthFailed, userMessage: "Google didn't accept the Gemini API key.", technicalDetail: detail,
                            suggestedAction: "Check it in Settings → Models & Keys.")
        }
        if status == 429 || reason.localizedCaseInsensitiveContains("quota") {
            return AppError(code: .providerRateLimited, userMessage: "The Gemini API key has reached its limit.", technicalDetail: detail, retryable: true)
        }
        if (error as? URLError)?.code == .notConnectedToInternet {
            return AppError(code: .providerUnavailable, userMessage: "This Mac is offline.", retryable: true)
        }
        return AppError(code: .providerUnavailable, userMessage: "Gemini Live disconnected. Try again.", technicalDetail: detail, retryable: true)
    }

    /// An idle connection is closed after two minutes, which is no problem: the next question opens another.
    private func lost(_ socket: URLSessionWebSocketTask, _ error: any Error) {
        guard socket === self.socket else { return }
        disconnect()
        guard let turn = current, turn.sent else { return }
        guard !turn.heard, !turn.retried else {
            // Anything done so far may have had an effect, so it is not asked again.
            return close(complete: false, throwing: Self.failure(error, socket))
        }
        turn.retried = true
        turn.sent = false
        delivery = Task { [delivery] in
            await delivery?.value
            await self.deliver(turn.id)
        }
    }

    // MARK: - A turn

    private func deliver(_ id: Int) async {
        do {
            let socket = try await connection()
            guard let turn = current, turn.id == id else { return }
            if generating { stale += 1 }
            generating = true
            turn.sent = true
            heardAt = .now
            let text = dialect.text(for: turn.turn, fresh: fresh)
            fresh = false
            do {
                if let jpeg = turn.turn.jpeg {
                    try await Self.write(["realtimeInput": ["video": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]]], to: socket)
                }
                try await Self.write(["clientContent": ["turns": [["role": "user", "parts": [["text": text]]]], "turnComplete": true]], to: socket)
            } catch { return lost(socket, error) }
            Task { await self.watch(id) }
        } catch {
            if current?.id == id { close(complete: false, throwing: error) }
        }
    }

    private func watch(_ id: Int) async {
        while current?.id == id {
            try? await Task.sleep(for: .milliseconds(500))
            guard current?.id == id, heardAt.duration(to: .now) > silenceLimit else { continue }
            disconnect()
            close(complete: false, throwing: AppError(code: .timeout, userMessage: "Gemini took too long to answer. Try again.", retryable: true))
        }
    }

    private func close(complete: Bool, throwing error: (any Error)? = nil) {
        guard let turn = current else { return }
        current = nil
        if turn.spoke { turn.output.yield(.speech(LiveSpeech(isLast: true))) }
        dialect.remember(turn.turn, reply: turn.reply, complete: complete)
        turn.output.finish(throwing: error)
    }

    private func handle(_ message: [String: Any], from socket: URLSessionWebSocketTask) async {
        guard socket === self.socket else { return }
        heardAt = .now
        if message["goAway"] != nil { retiring = true }
        // Until the question is on its way, what arrives still belongs to the one before.
        let turn = stale == 0 && current?.sent == true ? current : nil

        if let calls = (message["toolCall"] as? [String: Any])?["functionCalls"] as? [[String: Any]] {
            var answers: [[String: Any]] = []
            for call in calls {
                let arguments = call["args"] as? [String: Any] ?? [:]
                let command = Self.command(arguments)
                if let command, let turn {
                    turn.heard = true
                    turn.reply += "\n" + Self.line(arguments)
                    turn.output.yield(command)
                }
                let result = switch command {
                case nil: "Not understood. Check the arguments."
                case .step: "Started. The next message says how it went."
                default: "ok"
                }
                // Silent: the outcome of a step comes with the next picture, so this alone is nothing to talk about.
                answers.append(["id": call["id"] ?? "", "name": call["name"] ?? "", "response": ["result": result], "scheduling": "SILENT"])
            }
            try? await Self.write(["toolResponse": ["functionResponses": answers]], to: socket)
            guard socket === self.socket else { return }
        }

        guard let content = message["serverContent"] as? [String: Any] else { return }
        if let turn, turn === current {
            let parts = (content["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
            let audio = parts.reduce(into: Data()) { sound, part in
                guard let blob = part["inlineData"] as? [String: Any], (blob["mimeType"] as? String)?.hasPrefix("audio/") == true,
                      let data = (blob["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return }
                sound.append(data)
            }
            let words = (content["outputTranscription"] as? [String: Any])?["text"] as? String ?? ""
            if !audio.isEmpty || !words.isEmpty {
                (turn.heard, turn.spoke) = (true, true)
                turn.reply += words
                turn.output.yield(.speech(LiveSpeech(text: words, audio: audio)))
            }
        }
        guard content["turnComplete"] as? Bool == true,
              (content["interactionStatus"] as? String)?.hasSuffix("IN_PROGRESS") != true else { return }
        if stale > 0 { stale -= 1; return }
        generating = false
        if turn != nil { close(complete: true) }
    }

    // MARK: - What it can do

    private static func line(_ arguments: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: arguments, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The function's plain fields as the command the other models write.
    static func command(_ arguments: [String: Any]) -> LiveCommand? {
        guard let data = try? JSONSerialization.data(withJSONObject: arguments),
              var fields = try? JSONDecoder().decode([String: JSONValue].self, from: data), let kind = fields["do"]?.stringValue else { return nil }
        func pair(_ x: String, _ y: String) -> JSONValue? {
            guard let x = fields[x]?.doubleValue, let y = fields[y]?.doubleValue else { return nil }
            return .array([.double(x), .double(y)])
        }
        let first = pair("x", "y"), second = pair("x2", "y2")
        switch kind {
        case "step": fields["coord"] = first
        case "circle", "box", "highlight", "spotlight":
            if let a = first?.arrayValue, let b = second?.arrayValue { fields["rect"] = .array(a + b) } else { fields["at"] = first }
        case "arrow":
            fields["at"] = first
            fields["to"] = second
        case "stroke":
            fields["points"] = .array((fields["points"]?.arrayValue ?? []).compactMap { point in
                guard case .object(let point) = point, let x = point["x"]?.doubleValue, let y = point["y"]?.doubleValue else { return nil }
                return .array([.double(x), .double(y)])
            })
        default: fields["at"] = first
        }
        for name in ["x", "y", "x2", "y2"] { fields[name] = nil }
        return LiveCommandParser.command(fields)
    }

    static var function: [String: Any] {
        func text(_ description: String, _ choices: [String]? = nil) -> [String: Any] {
            var field: [String: Any] = ["type": "STRING", "description": description]
            field["enum"] = choices
            return field
        }
        func list(_ description: String) -> [String: Any] {
            ["type": "ARRAY", "items": ["type": "STRING"], "description": description]
        }
        let number: [String: Any] = ["type": "NUMBER"]
        return [
            "name": "screen",
            "description": "Does one thing on the user's screen, at once. Call it several times for several things.",
            "behavior": "NON_BLOCKING",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "do": text("What to do", ["note", "point", "circle", "box", "highlight", "spotlight", "arrow", "stroke", "clear",
                                              "step", "model3d", "model3d_view", "done", "ignore"]),
                    "x": ["type": "NUMBER", "description": "0 at the left edge of the picture, 1000 at the right"],
                    "y": ["type": "NUMBER", "description": "0 at the top edge of the picture, 1000 at the bottom"],
                    "x2": number, "y2": number,
                    "points": ["type": "ARRAY", "items": ["type": "OBJECT", "properties": ["x": number, "y": number]], "description": "For stroke"],
                    "text": text("For note, and for a step that types or sets a value"),
                    "label": text("A few words beside a mark"),
                    "action": text("For step", ["press", "click", "set_value", "double_click", "right_click", "type", "key", "menu",
                                                "scroll", "open_app", "open_url", "wait", "give_up"]),
                    "intent": text("For step: what it does, in plain words"),
                    "ref": text("For step: a ref from the control list"),
                    "keys": list("For key, such as cmd and t"),
                    "menu_path": list("For menu: the titles from the menu bar down"),
                    "bundle_id": text("For open_app"),
                    "url": text("For open_url"),
                    "direction": text("For scroll", ["up", "down", "left", "right"]),
                    "needs_confirmation": ["type": "BOOLEAN", "description": "For any step that sends, buys, posts, deletes or cannot be undone"],
                    "prompt": text("For model3d"),
                    "focus": list("For model3d_view: exact part names"),
                    "to": text("For model3d_view: next, back, close or a step number")
                ] as [String: Any],
                "required": ["do"]
            ] as [String: Any]
        ]
    }

    static let instructions = """
    You are Rot, a voice assistant living on the user's Mac. Each message may come with a picture of their screen, a list \
    of controls with refs, and what happened after your last steps. Lines starting "User:" are the user speaking or typing.

    You answer by talking. Everything else goes through the screen function, one thing a call:
    - note: a card that stays on screen, with its text at x,y
    - point: marks x,y with a label
    - circle, box, highlight, spotlight: around the area from x,y to x2,y2
    - arrow: from x,y to its tip at x2,y2
    - stroke: a line through points
    - clear: removes your marks and notes
    - step: works in the user's apps
    - model3d and model3d_view: 3D objects
    - done: the request is finished. ignore: the speech was not meant for you.
    x and y run from 0 to 1000 across and down the picture, and so do the boxes in the control list. Aim at the middle of the thing.
    Never read out coordinates, refs or the names of functions. Where the rules below tell you to say something, say it \
    aloud. Where they tell you to add done or reply with ignore, call screen with that. "coord" means x and y.

    \(LiveInstructions.rules)
    """
}
