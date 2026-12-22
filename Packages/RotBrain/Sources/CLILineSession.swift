import RotCore
import Darwin
import Foundation

/// Turns streamed text into items, one per line.
public protocol LineParser {
    associatedtype Item
    init()
    mutating func feed(_ text: String) -> [Item]
    mutating func finish() -> [Item]
}

/// What one kind of session reads, and what a relaunched process must be told so that it still remembers.
public protocol SessionDialect: Sendable {
    associatedtype Parser: LineParser
    associatedtype Command: Sendable
    init()
    /// Called for each item as it is handed on, so never for one the caller did not get.
    mutating func accept(_ item: Parser.Item) -> Command
    /// The words to send. `fresh` is the first message of a new process.
    mutating func text(for turn: LiveModelTurn, fresh: Bool) -> String
    /// Called when a reply ends. `complete` is false when it was interrupted.
    mutating func remember(_ turn: LiveModelTurn, reply: String, complete: Bool)
}

/// One `claude` process kept open for a whole session, so a question costs no start-up and the model remembers.
public actor CLILineSession<Dialect: SessionDialect> {
    private typealias Output = AsyncThrowingStream<Dialect.Command, any Error>.Continuation
    private struct Died: Error {}

    private final class Running: @unchecked Sendable {
        let cli: RunningCLI
        var turns = 0, pictures = 0, bytes = 0
        init(_ cli: RunningCLI) { self.cli = cli }
    }

    private let client: CLIBridgeClient
    private let arguments: [String]
    private let pictureLimit: Int
    private let byteLimit: Int
    private let silenceLimit: Duration

    private var running: Running?
    var dialect = Dialect()
    private var pump: Task<Void, Never>?
    private var outputs: [Int: Output] = [:]
    private var latest = 0, interrupted = 0, ended = 0

    init(claude model: String, effort: String, instructions: String, executableOverride: String?, searchDirectories: [String]?,
         pictureLimit: Int, byteLimit: Int, silenceLimit: Duration) {
        client = CLIBridgeClient(engine: .claude, executableOverride: executableOverride, searchDirectories: searchDirectories)
        arguments = [
            "-p",
            "--no-session-persistence",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--tools", "",
            "--strict-mcp-config",
            "--setting-sources", "",
            "--disable-slash-commands",
            "--effort", effort,
            "--system-prompt", instructions,
            "--model", model
        ]
        self.pictureLimit = pictureLimit
        self.byteLimit = byteLimit
        self.silenceLimit = silenceLimit
    }

    deinit { running?.cli.cleanUp() }

    public func warmUp() { _ = try? process() }

    public func send(_ turn: LiveModelTurn) -> AsyncThrowingStream<Dialect.Command, any Error> {
        interrupt()
        latest += 1
        let id = latest
        let (stream, output) = AsyncThrowingStream<Dialect.Command, any Error>.makeStream()
        outputs[id] = output
        output.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            Task { await self?.interrupt(upTo: id) }
        }
        let previous = pump
        pump = Task {
            await previous?.value
            await self.answer(turn, id: id)
        }
        return stream
    }

    /// Only marks the turn. `exchange` does all writing, so a request never lands inside a half-written message.
    public func interrupt() { interrupt(upTo: latest) }

    private func interrupt(upTo id: Int) {
        interrupted = max(interrupted, id)
        for (key, output) in outputs where key <= id {
            output.finish()
            outputs[key] = nil
        }
    }

    public func end() {
        ended = latest
        interrupt()
        dialect = Dialect()
        stop()
    }

    private func process() throws -> Running {
        if let running, running.cli.process.isRunning { return running }
        stop()
        guard let executable = client.resolveExecutable() else {
            throw AppError(code: .noProviderConfigured, userMessage: "Claude CLI was not found.",
                           suggestedAction: "Install claude CLI and sign in.")
        }
        let cli = try client.launch(executable, arguments: arguments, in: CLIBridgeClient.makeWorkFolder())
        let new = Running(cli)
        running = new
        return new
    }

    private func stop() {
        running?.cli.cleanUp()
        running = nil
    }

    private func answer(_ turn: LiveModelTurn, id: Int) async {
        var retried = false
        var yielded = false
        var failure: (any Error)?
        while id > ended {
            do {
                try await exchange(try process(), turn, id: id, yielded: &yielded)
            } catch is Died {
                stop()
                // Once a command is out it may have been acted on, so asking again could repeat it.
                if !retried && !yielded && id > interrupted { retried = true; continue }
                failure = AppError(code: .providerUnavailable, userMessage: "Claude stopped unexpectedly. Try again.", retryable: true)
            } catch {
                stop()
                failure = error
            }
            break
        }
        outputs.removeValue(forKey: id)?.finish(throwing: failure)
        if let running, running.pictures >= pictureLimit || running.bytes >= byteLimit {
            // Swapped between questions, so the new one has booted before the next.
            stop()
            warmUp()
        }
    }

    private func exchange(_ running: Running, _ turn: LiveModelTurn, id: Int, yielded: inout Bool) async throws {
        var content: [[String: Any]] = [["type": "text", "text": dialect.text(for: turn, fresh: running.turns == 0)]]
        if let jpeg = turn.jpeg {
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]])
        }
        var input = try Self.line(["type": "user", "message": ["role": "user", "content": content]])
        running.turns += 1
        running.pictures += turn.jpeg == nil ? 0 : 1
        running.bytes += input.count

        let cli = running.cli
        var buffer = [UInt8](repeating: 0, count: 32768)
        // Anything still in the pipe belongs to an earlier turn.
        while Darwin.read(cli.stdout.fileHandleForReading.fileDescriptor, &buffer, buffer.count) > 0 {}

        var parser = Dialect.Parser()
        var reply = "", line = Data(), offset = 0
        var begun = false, finished = false
        var stopped: ContinuousClock.Instant?
        var heard = ContinuousClock.now
        let started = heard, ttft = TTFTBox()

        func emit(_ items: [Dialect.Parser.Item]) {
            guard id > interrupted, let output = outputs[id] else { return }
            for item in items {
                output.yield(dialect.accept(item))
                yielded = true
            }
        }
        func consume(_ bytes: Data) throws {
            guard let text = String(data: bytes, encoding: .utf8), let json = CLIBridgeClient.object(in: text) else { return }
            let type = json["type"] as? String
            if type == "stream_event" || json["subtype"] as? String == "init" { begun = true }
            if type == "result" {
                if id > interrupted, let problem = CLIBridgeClient.problem(in: text) {
                    throw CLIBridgeClient.failure(problem, engine: .claude)
                }
                finished = true
                return
            }
            for case .textDelta(let delta) in CLIBridgeClient.parseLine(text, engine: .claude, started: started, ttftBox: ttft, alreadySawText: true) {
                reply += delta
                emit(parser.feed(delta))
            }
        }

        while !finished {
            var progress = false
            let exited = !cli.process.isRunning
            // An interrupt sent before the CLI has taken up the question is silently lost.
            if stopped == nil && id <= interrupted && begun && offset == input.count {
                input.append(try Self.line(["type": "control_request", "request_id": "stop-\(id)", "request": ["subtype": "interrupt"]]))
                stopped = .now
            }
            if offset < input.count {
                let count = input.withUnsafeBytes {
                    Darwin.write(cli.stdin.fileHandleForWriting.fileDescriptor, $0.baseAddress!.advanced(by: offset), min(32768, input.count - offset))
                }
                if count > 0 { offset += count; progress = true }
                else if count < 0 && errno != EAGAIN && errno != EINTR { throw Died() }
            }
            _ = Darwin.read(cli.stderr.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            let count = Darwin.read(cli.stdout.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                progress = true
                heard = .now
                var part = buffer[..<count]
                while !finished, let end = part.firstIndex(of: 10) {
                    line.append(contentsOf: part[..<end])
                    try consume(line)
                    line.removeAll(keepingCapacity: true)
                    part = part[(end + 1)...]
                }
                line.append(contentsOf: part)
                guard line.count <= 4_194_304 else { throw BrainService.invalidReply }
            }
            if finished { break }
            if !progress && exited {
                try consume(line)
                if finished { break }
                throw Died()
            }
            if let stopped, stopped.duration(to: .now) > .seconds(2) {
                // It did not stop. A fresh process with the recap is the sure way.
                stop()
                break
            }
            guard heard.duration(to: .now) < silenceLimit else { throw CLIBridgeClient.expired }
            if !progress {
                try await Task.sleep(for: .milliseconds(3))
                // Ended or replaced while waiting: its pipes are closed.
                guard self.running === running else { return }
            }
        }
        emit(parser.finish())
        guard id > ended else { return }
        dialect.remember(turn, reply: reply, complete: id > interrupted)
    }

    private static func line(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        return data
    }
}
