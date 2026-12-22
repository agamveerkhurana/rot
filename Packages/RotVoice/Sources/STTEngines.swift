import AVFoundation
import RotCore
import RotPlatform
import Foundation
import Speech

/// Zero-download default STT engine per locked decision C6:
/// - macOS 26+: native `SpeechAnalyzer` + `SpeechTranscriber` (with `AnalysisContext` keyterms).
/// - macOS 14.2–15: on-device `SFSpeechRecognizer` fallback.
public final class AppleNativeSTTEngine: STTEngine {
    public let id = "apple.native"
    public let isLocal = true
    private let logger = DiagnosticLogger(category: "stt-apple")

    public init() {}

    public func checkAvailability(locale: Locale) async throws {
        if #available(macOS 26.0, *) {
            guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale),
                  await SpeechTranscriber.installedLocales.contains(supported) else {
                throw AppError(code: .voiceFailed, userMessage: "Install on-device speech recognition for this language before recording.")
            }
        } else {
            guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
                throw AppError(code: .permissionDenied, userMessage: "Allow Speech Recognition for Rot before recording.")
            }
            guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable,
                  recognizer.supportsOnDeviceRecognition else {
                throw AppError(code: .voiceFailed, userMessage: "Local speech recognition is unavailable for this language.")
            }
        }
    }

    public func stream(
        audio: AsyncStream<AudioChunk>,
        locale: Locale = Locale(identifier: "en-US"),
        keyterms: [String] = []
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if #available(macOS 26.0, *) {
                        try await self.runSpeechAnalyzer(
                            audio: audio,
                            locale: locale,
                            keyterms: keyterms,
                            continuation: continuation
                        )
                    } else {
                        try await self.runLegacySFSpeech(
                            audio: audio,
                            locale: locale,
                            keyterms: keyterms,
                            continuation: continuation
                        )
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    self.logger.warning("apple_stt_failed", detail: String(describing: type(of: error)))
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    @available(macOS 26.0, *)
    private func runSpeechAnalyzer(
        audio: AsyncStream<AudioChunk>,
        locale: Locale,
        keyterms: [String],
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) async throws {
        guard let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw AppError(code: .voiceFailed, userMessage: "Unsupported transcription language.")
        }
        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        if !keyterms.isEmpty {
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = keyterms
            try? await analyzer.setContext(ctx)
        }

        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            ?? AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        try await analyzer.prepareToAnalyze(in: targetFormat)

        let inputStream = AsyncStream<AnalyzerInput> { inputCont in
            let feedTask = Task {
                let srcFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
                let converter = AVAudioConverter(from: srcFormat, to: targetFormat)
                for await chunk in audio {
                    if Task.isCancelled { break }
                    guard let srcBuf = Self.makePCMBuffer(chunk.samples, format: srcFormat) else { continue }
                    if targetFormat == srcFormat || converter == nil {
                        inputCont.yield(AnalyzerInput(buffer: srcBuf))
                    } else if let converter, let converted = Self.convertBuffer(srcBuf, to: targetFormat, via: converter) {
                        inputCont.yield(AnalyzerInput(buffer: converted))
                    }
                }
                inputCont.finish()
            }
            inputCont.onTermination = { _ in feedTask.cancel() }
        }

        let resultsTask = Task {
            for try await result in transcriber.results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                continuation.yield(result.isFinal ? .final(text) : .partial(text))
            }
        }

        do {
            try await analyzer.start(inputSequence: inputStream)
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            try await resultsTask.value
        } catch {
            resultsTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private func runLegacySFSpeech(
        audio: AsyncStream<AudioChunk>,
        locale: Locale,
        keyterms: [String],
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) async throws {
        try await checkAvailability(locale: locale)
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw AppError(code: .voiceFailed, userMessage: "On-device speech recognition is unavailable.")
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.contextualStrings = keyterms

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let taskBox = RecognitionTaskBox()
        let streamDone = AsyncStream<Result<Void, Error>> { doneCont in
            taskBox.task = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        continuation.yield(result.isFinal ? .final(text) : .partial(text))
                    }
                    if result.isFinal {
                        doneCont.yield(.success(()))
                        doneCont.finish()
                    }
                } else if let error {
                    doneCont.yield(.failure(error))
                    doneCont.finish()
                }
            }
        }

        let feed = Task {
            for await chunk in audio {
                if Task.isCancelled { break }
                if let buf = Self.makePCMBuffer(chunk.samples, format: format) {
                    request.append(buf)
                }
            }
            request.endAudio()
        }

        defer {
            feed.cancel()
            taskBox.task?.cancel()
        }

        for await status in streamDone {
            if case .failure(let err) = status { throw err }
            break
        }
    }

    private final class RecognitionTaskBox: @unchecked Sendable {
        var task: SFSpeechRecognitionTask?
    }

    private static func makePCMBuffer(_ samples: [Float], format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        return buffer
    }

    private static func convertBuffer(
        _ input: AVAudioPCMBuffer,
        to format: AVAudioFormat,
        via converter: AVAudioConverter
    ) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / input.format.sampleRate
        let cap = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio) + 32)
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return nil }
        var sent = false
        var err: NSError?
        converter.convert(to: output, error: &err) { _, status in
            if sent {
                status.pointee = .noDataNow
                return nil
            }
            sent = true
            status.pointee = .haveData
            return input
        }
        return err == nil ? output : nil
    }
}

/// Injectable WebSocket transport for testing cloud STT/TTS without network calls.
public protocol WebSocketTransport: Sendable {
    func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection
}

public protocol WebSocketConnection: Sendable {
    func sendData(_ data: Data) async throws
    func sendText(_ text: String) async throws
    func receive() async throws -> WebSocketFrame
    func close() async
}

public enum WebSocketFrame: Equatable, Sendable {
    case text(String)
    case data(Data)
}

public struct URLSessionWebSocketTransport: WebSocketTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let task = session.webSocketTask(with: req)
        task.resume()
        return LiveWebSocketConnection(task: task)
    }

    private final class LiveWebSocketConnection: WebSocketConnection, @unchecked Sendable {
        let task: URLSessionWebSocketTask
        init(task: URLSessionWebSocketTask) { self.task = task }

        func sendData(_ data: Data) async throws {
            try await task.send(.data(data))
        }

        func sendText(_ text: String) async throws {
            try await task.send(.string(text))
        }

        func receive() async throws -> WebSocketFrame {
            switch try await task.receive() {
            case .string(let s): return .text(s)
            case .data(let d): return .data(d)
            @unknown default: return .data(Data())
            }
        }

        func close() async {
            task.cancel(with: .normalClosure, reason: nil)
        }
    }
}

/// Opt-in Deepgram Nova-3 / Flux WebSocket streaming STT adapter (API key fetched from Keychain).
public final class DeepgramSTTEngine: STTEngine {
    public static let secretAccount = "deepgram_api_key"
    public let id: String
    public let isLocal = false
    public let model: String
    private let secrets: any SecretStoring
    private let transport: any WebSocketTransport
    private let baseURL: String

    public init(
        model: String = "flux-general-en",
        baseURL: String = "wss://api.deepgram.com/v1/listen",
        secrets: any SecretStoring,
        transport: any WebSocketTransport = URLSessionWebSocketTransport()
    ) {
        self.id = "deepgram.\(model)"
        self.model = model
        self.baseURL = baseURL
        self.secrets = secrets
        self.transport = transport
    }

    public static func parseTranscriptFrame(_ jsonText: String) -> TranscriptEvent? {
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let channel = obj["channel"] as? [String: Any],
              let alternatives = channel["alternatives"] as? [[String: Any]],
              let transcript = alternatives.first?["transcript"] as? String else {
            return nil
        }
        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let isFinal = (obj["is_final"] as? Bool) ?? (obj["speech_final"] as? Bool) ?? false
        return isFinal ? .final(cleaned) : .partial(cleaned)
    }

    public static func floatToPCM16LE(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            var int16 = Int16((clamped * 32767.0).rounded()).littleEndian
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        return data
    }

    public func buildURL(locale: Locale, keyterms: [String]) throws -> URL {
        guard var components = URLComponents(string: baseURL) else {
            throw AppError(code: .invalidInput, userMessage: "Invalid Deepgram endpoint URL.")
        }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "model", value: model),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "language", value: locale.language.languageCode?.identifier ?? "en")
        ]
        for term in keyterms.prefix(50) where !term.isEmpty {
            items.append(URLQueryItem(name: "keyterm", value: term))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw AppError(code: .invalidInput, userMessage: "Failed to construct Deepgram WebSocket URL.")
        }
        return url
    }

    public func stream(
        audio: AsyncStream<AudioChunk>,
        locale: Locale = Locale(identifier: "en-US"),
        keyterms: [String] = []
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let key = try await self.secrets.get(account: Self.secretAccount), !key.isEmpty else {
                        throw AppError(
                            code: .noProviderConfigured,
                            userMessage: "Deepgram API key is not configured.",
                            suggestedAction: "Add your Deepgram key in Settings → Voice."
                        )
                    }
                    let url = try self.buildURL(locale: locale, keyterms: keyterms)
                    let conn = try await self.transport.connect(url: url, headers: ["Authorization": "Token \(key)"])
                    let sendTask = Task {
                        for await chunk in audio {
                            if Task.isCancelled { break }
                            try await conn.sendData(Self.floatToPCM16LE(chunk.samples))
                        }
                        try? await conn.sendText(#"{"type":"CloseStream"}"#)
                    }
                    defer {
                        sendTask.cancel()
                        Task { await conn.close() }
                    }
                    while !Task.isCancelled {
                        let frame = try await conn.receive()
                        if case .text(let json) = frame, let event = Self.parseTranscriptFrame(json) {
                            continuation.yield(event)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Registry for optional downloadable CoreML voice packs (Parakeet-TDT-0.6B-v3 + Kokoro-82M).
public actor LocalVoicePackRegistry {
    private var providers: [String: any LocalVoicePackProvider] = [:]

    public init() {}

    public func register(_ provider: any LocalVoicePackProvider) {
        providers[provider.descriptor.id] = provider
    }

    public func availableDescriptors() async -> [LocalVoicePackDescriptor] {
        var result: [LocalVoicePackDescriptor] = []
        for provider in providers.values.sorted(by: { $0.descriptor.id < $1.descriptor.id }) {
            let installed = await provider.isInstalled()
            let d = provider.descriptor
            result.append(LocalVoicePackDescriptor(
                id: d.id,
                name: d.name,
                estimatedBytes: d.estimatedBytes,
                summary: d.summary,
                installed: installed
            ))
        }
        if result.isEmpty {
            result.append(.parakeetAndKokoro)
        }
        return result
    }

    public func provider(id: String) -> (any LocalVoicePackProvider)? {
        providers[id]
    }
}
