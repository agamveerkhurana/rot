import AVFoundation
import RotCore
import RotPlatform
import Foundation

/// Zero-download default TTS engine per C6:
/// - Explicitly prefers `.premium` -> `.enhanced` -> `.default` quality `AVSpeechSynthesisVoice`.
/// - Locks language instead of guessing per short utterance.
/// - Emits word-boundary `SpeechCue`s and stops immediately (`<35 ms`).
public final class AppleEnhancedTTSEngine: NSObject, TTSEngine, @unchecked Sendable {
    public let id = "apple.enhanced"
    public let isLocal = true

    private let synthQueue = DispatchQueue(label: "io.github.agamveerkhurana.rot.tts.apple")
    private let synthesizer = AVSpeechSynthesizer()
    private let stateLock = NSLock()
    private var activeCompletion: (@Sendable () -> Void)?
    private var activeWordCue: (@Sendable (SpeechCue) -> Void)?
    private var currentUtteranceID: ObjectIdentifier?
    private var wordIndexCounter = 0

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    public static func selectBestVoice(
        preferredId: String? = nil,
        languageCode: String = "en-US",
        available: [AVSpeechSynthesisVoice] = AVSpeechSynthesisVoice.speechVoices()
    ) -> AVSpeechSynthesisVoice? {
        if let preferredId, preferredId != "system.auto",
           let exact = available.first(where: { $0.identifier == preferredId }) {
            return exact
        }
        let prefix = languageCode.split(separator: "-").first.map(String.init) ?? languageCode
        let matching = available.filter { $0.language == languageCode }
        let pool = matching.isEmpty ? available.filter { $0.language.hasPrefix(prefix) } : matching
        if let premium = pool.first(where: { $0.quality == .premium }) { return premium }
        if let enhanced = pool.first(where: { $0.quality == .enhanced }) { return enhanced }
        return pool.first ?? AVSpeechSynthesisVoice(language: languageCode)
    }

    public func speak(
        text: String,
        preset: VoicePreset = .systemAuto,
        speed: Double = 1.0,
        languageCode: String? = nil,
        onWordCue: (@Sendable (SpeechCue) -> Void)? = nil
    ) async throws {
        let spoken = SpeechTextNormalizer.sanitizeForSpeech(text)
        guard !spoken.isEmpty else { return }

        stopImmediate()

        let resolvedLang = languageCode ?? preset.languageCode
        let utterance = AVSpeechUtterance(string: spoken)
        utterance.rate = SpeechTextNormalizer.mapAppleSpeechRate(speed)
        utterance.voice = Self.selectBestVoice(preferredId: preset.id, languageCode: resolvedLang)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let finishedBox = OnceFlag()
                let resumeOnce: @Sendable () -> Void = {
                    if finishedBox.trip() {
                        continuation.resume()
                    }
                }
                self.stateLock.lock()
                self.currentUtteranceID = ObjectIdentifier(utterance)
                self.activeCompletion = resumeOnce
                self.activeWordCue = onWordCue
                self.wordIndexCounter = 0
                self.stateLock.unlock()

                let utteranceBox = UtteranceBox(utterance)
                self.synthQueue.async { [weak self] in
                    self?.synthesizer.speak(utteranceBox.value)
                }

                // Per-utterance watchdog — NEVER permanently mutes subsequent turns/steps!
                let timeoutSec = max(4.0, 4.0 + Double(spoken.count) / 6.0 / max(0.6, speed))
                Task {
                    try? await Task.sleep(for: .seconds(timeoutSec))
                    if finishedBox.trip() {
                        self.stopImmediate()
                        continuation.resume()
                    }
                }
            }
        } onCancel: {
            self.stopImmediate()
        }
    }

    public func stopImmediate() {
        stateLock.lock()
        let callback = activeCompletion
        activeCompletion = nil
        activeWordCue = nil
        currentUtteranceID = nil
        stateLock.unlock()
        synthesizer.stopSpeaking(at: .immediate)
        callback?()
    }

    private final class UtteranceBox: @unchecked Sendable {
        let value: AVSpeechUtterance
        init(_ value: AVSpeechUtterance) { self.value = value }
    }

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var tripped = false
        func trip() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if tripped { return false }
            tripped = true
            return true
        }
    }
}

extension AppleEnhancedTTSEngine: AVSpeechSynthesizerDelegate {
    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        stateLock.lock()
        guard currentUtteranceID == ObjectIdentifier(utterance), let cueHandler = activeWordCue else {
            stateLock.unlock()
            return
        }
        let offset = wordIndexCounter
        wordIndexCounter += 1
        stateLock.unlock()
        cueHandler(SpeechCue(stepIndex: 0, wordOffset: offset, action: "word"))
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        stateLock.lock()
        guard currentUtteranceID == ObjectIdentifier(utterance) else {
            stateLock.unlock()
            return
        }
        let callback = activeCompletion
        activeCompletion = nil
        activeWordCue = nil
        currentUtteranceID = nil
        stateLock.unlock()
        callback?()
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        speechSynthesizer(synthesizer, didFinish: utterance)
    }
}

/// Injectable streaming HTTP client for cloud TTS unit tests.
public protocol HTTPStreamingTransport: Sendable {
    func streamPOST(url: URL, headers: [String: String], body: Data) async throws -> AsyncThrowingStream<Data, Error>
}

public struct URLSessionHTTPStreamingTransport: HTTPStreamingTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func streamPOST(url: URL, headers: [String: String], body: Data) async throws -> AsyncThrowingStream<Data, Error> {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let (bytes, response) = try await session.bytes(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw AppError(
                code: http.statusCode == 401 ? .providerAuthFailed : .providerUnavailable,
                userMessage: "Cloud TTS provider rejected the request.",
                technicalDetail: "status=\(http.statusCode)",
                retryable: http.statusCode >= 500
            )
        }
        return AsyncThrowingStream { cont in
            let task = Task {
                do {
                    var chunk = Data()
                    chunk.reserveCapacity(4096)
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        chunk.append(byte)
                        if chunk.count >= 4096 {
                            cont.yield(chunk)
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty { cont.yield(chunk) }
                    cont.finish()
                } catch is CancellationError {
                    cont.finish()
                } catch {
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }
}

/// Opt-in Cartesia Sonic ultra-low-latency streaming TTS adapter.
public final class CartesiaTTSEngine: TTSEngine, @unchecked Sendable {
    public static let secretAccount = "cartesia_api_key"
    public let id = "cartesia.sonic"
    public let isLocal = false
    private let secrets: any SecretStoring
    private let http: any HTTPStreamingTransport
    private let endpoint: URL
    private let lock = NSLock()
    private var activeTask: Task<Void, Never>?
    private var onAudioChunk: (@Sendable (Data) -> Void)?

    public init(
        endpoint: URL = URL(string: "https://api.cartesia.ai/tts/bytes")!,
        secrets: any SecretStoring,
        http: any HTTPStreamingTransport = URLSessionHTTPStreamingTransport(),
        onAudioChunk: (@Sendable (Data) -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.secrets = secrets
        self.http = http
        self.onAudioChunk = onAudioChunk
    }

    public func buildRequestBody(text: String, voiceId: String, speed: Double) throws -> Data {
        let payload: [String: Any] = [
            "model_id": "sonic-2",
            "transcript": text,
            "voice": ["mode": "id", "id": voiceId],
            "output_format": ["container": "raw", "encoding": "pcm_f32le", "sample_rate": 24000],
            "speed": speed >= 1.15 ? "fast" : (speed <= 0.9 ? "slow" : "normal")
        ]
        return try JSONSerialization.data(withJSONObject: payload)
    }

    public func speak(
        text: String,
        preset: VoicePreset,
        speed: Double = 1.0,
        languageCode: String? = nil,
        onWordCue: (@Sendable (SpeechCue) -> Void)? = nil
    ) async throws {
        guard let key = try await secrets.get(account: Self.secretAccount), !key.isEmpty else {
            throw AppError(code: .noProviderConfigured, userMessage: "Cartesia API key is not configured.")
        }
        let body = try buildRequestBody(text: SpeechTextNormalizer.sanitizeForSpeech(text), voiceId: preset.id, speed: speed)
        let headers = [
            "X-API-Key": key,
            "Cartesia-Version": "2025-04-16",
            "Content-Type": "application/json"
        ]
        let stream = try await http.streamPOST(url: endpoint, headers: headers, body: body)
        for try await pcmChunk in stream {
            try Task.checkCancellation()
            onAudioChunk?(pcmChunk)
        }
    }

    public func stopImmediate() {
        lock.lock()
        let t = activeTask
        activeTask = nil
        lock.unlock()
        t?.cancel()
    }
}

/// Opt-in ElevenLabs Flash v2.5 streaming TTS adapter.
public final class ElevenLabsTTSEngine: TTSEngine, @unchecked Sendable {
    public static let secretAccount = "elevenlabs_api_key"
    public let id = "elevenlabs.flash-v2.5"
    public let isLocal = false
    private let secrets: any SecretStoring
    private let http: any HTTPStreamingTransport
    private let baseURL: String
    private let onAudioChunk: (@Sendable (Data) -> Void)?

    public init(
        baseURL: String = "https://api.elevenlabs.io/v1/text-to-speech",
        secrets: any SecretStoring,
        http: any HTTPStreamingTransport = URLSessionHTTPStreamingTransport(),
        onAudioChunk: (@Sendable (Data) -> Void)? = nil
    ) {
        self.baseURL = baseURL
        self.secrets = secrets
        self.http = http
        self.onAudioChunk = onAudioChunk
    }

    public func buildURL(voiceId: String) throws -> URL {
        guard let url = URL(string: "\(baseURL)/\(voiceId)/stream?output_format=pcm_24000") else {
            throw AppError(code: .invalidInput, userMessage: "Invalid ElevenLabs voice URL.")
        }
        return url
    }

    public func speak(
        text: String,
        preset: VoicePreset,
        speed: Double = 1.0,
        languageCode: String? = nil,
        onWordCue: (@Sendable (SpeechCue) -> Void)? = nil
    ) async throws {
        guard let key = try await secrets.get(account: Self.secretAccount), !key.isEmpty else {
            throw AppError(code: .noProviderConfigured, userMessage: "ElevenLabs API key is not configured.")
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "text": SpeechTextNormalizer.sanitizeForSpeech(text),
            "model_id": "eleven_flash_v2_5",
            "voice_settings": ["speed": min(1.2, max(0.7, speed))]
        ])
        let headers = [
            "xi-api-key": key,
            "Content-Type": "application/json"
        ]
        let stream = try await http.streamPOST(url: try buildURL(voiceId: preset.id), headers: headers, body: body)
        for try await pcmChunk in stream {
            try Task.checkCancellation()
            onAudioChunk?(pcmChunk)
        }
    }

    public func stopImmediate() {}
}
