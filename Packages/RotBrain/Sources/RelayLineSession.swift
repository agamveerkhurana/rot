import Foundation
import RotCore

/// The same conversation as `CLILineSession`, for a provider that keeps nothing between questions.
/// Each one carries what the dialect remembers, so it takes a little longer to start.
public actor RelayLineSession<Dialect: SessionDialect> {
    private let client: any BrainProviderClient
    private let key: @Sendable () async throws -> String?
    private let model: String
    private let instructions: String
    private let maxTokens: Int
    private let silenceLimit: TimeInterval
    private(set) var dialect = Dialect()
    private var work: Task<Void, Never>?
    private var latest = 0

    init(client: any BrainProviderClient, key: @escaping @Sendable () async throws -> String? = { nil }, model: String,
         instructions: String, maxTokens: Int, silenceLimit: TimeInterval) {
        self.client = client
        self.key = key
        self.model = model
        self.instructions = instructions
        self.maxTokens = maxTokens
        self.silenceLimit = silenceLimit
    }

    public func warmUp() {}

    public func send(_ turn: LiveModelTurn) -> AsyncThrowingStream<Dialect.Command, any Error> {
        interrupt()
        latest += 1
        let id = latest, previous = work
        let (stream, output) = AsyncThrowingStream<Dialect.Command, any Error>.makeStream()
        let task = Task {
            // The last answer is noted before the next question is written.
            await previous?.value
            await self.answer(turn, id: id, output)
        }
        work = task
        output.onTermination = { if case .cancelled = $0 { task.cancel() } }
        return stream
    }

    public func interrupt() { work?.cancel() }

    public func end() async {
        interrupt()
        await work?.value
        work = nil
        dialect = Dialect()
    }

    private func answer(_ turn: LiveModelTurn, id: Int, _ output: AsyncThrowingStream<Dialect.Command, any Error>.Continuation) async {
        var parser = Dialect.Parser(), reply = ""
        func emit(_ items: [Dialect.Parser.Item]) {
            for item in items where !Task.isCancelled { output.yield(dialect.accept(item)) }
        }
        do {
            try Task.checkCancellation()
            let request = BrainProviderRequest(
                turnId: .new(), modelId: model, systemPrompt: instructions,
                messages: [BrainMessage(role: .user, text: dialect.text(for: turn, fresh: true), imageData: turn.jpeg,
                                        imageMimeType: turn.jpeg == nil ? nil : "image/jpeg")],
                maxOutputTokens: maxTokens, thinkingLevel: .low, timeoutSeconds: silenceLimit)
            for try await chunk in client.stream(request, apiKey: try await key()) {
                try Task.checkCancellation()
                guard case .textDelta(let text) = chunk else { continue }
                reply += text
                emit(parser.feed(text))
            }
            emit(parser.finish())
            dialect.remember(turn, reply: reply, complete: !Task.isCancelled)
            output.finish()
        } catch {
            dialect.remember(turn, reply: reply, complete: false)
            Task.isCancelled ? output.finish() : output.finish(throwing: error)
        }
    }
}

extension RelayLineSession: LiveModelStreaming where Dialect == LiveDialect {
    public nonisolated var usesGrid: Bool { true }

    /// A live session through the Codex command line, signed in with the user's own ChatGPT account.
    public static func codex(executableOverride: String? = nil) -> RelayLineSession<LiveDialect> {
        RelayLineSession(client: CLIBridgeClient(engine: .codex, executableOverride: executableOverride),
                         model: ProviderDefaults.defaultModel(for: .codexCLI, role: .fast),
                         instructions: LiveInstructions.lines(coordinates: "0 to 1000 across and 0 to 1000 down the attached picture"),
                         maxTokens: 4096, silenceLimit: 60)
    }
}

/// Designs 3D objects through Codex or Gemini.
public actor RelayModelBuilder: ModelBuilding {
    private let session: RelayLineSession<ModelDialect>

    init(_ session: RelayLineSession<ModelDialect>) { self.session = session }

    public static func codex(executableOverride: String? = nil) -> RelayModelBuilder {
        RelayModelBuilder(RelayLineSession(
            client: CLIBridgeClient(engine: .codex, executableOverride: executableOverride),
            model: ProviderDefaults.defaultModel(for: .codexCLI, role: .fast),
            instructions: ModelBuilderSession.instructions, maxTokens: 32_000, silenceLimit: 240))
    }

    public static func gemini(model: String, key: @escaping @Sendable () async throws -> String?) -> RelayModelBuilder {
        RelayModelBuilder(RelayLineSession(client: GeminiClient(), key: key, model: model,
                                           instructions: ModelBuilderSession.instructions, maxTokens: 32_000, silenceLimit: 150))
    }

    public func warmUp() async {}
    public func build(_ request: String, jpeg: Data?) async -> AsyncThrowingStream<ModelCommand, any Error> {
        await session.send(.init(text: "Request: \(request)", jpeg: jpeg))
    }
    public func interrupt() async { await session.interrupt() }
    public func end() async { await session.end() }
}
