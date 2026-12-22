import AVFoundation
import RotCore
import RotPlatform
import Foundation

/// Single shared `AVAudioEngine` for RotVoice (and Drive AEC speech interrupts).
/// - Uses `LockFreeAudioRingBuffer` so the Core Audio render thread performs zero `lock()` and zero heap allocs.
/// - Resamples cleanly to 16 kHz mono Float32 off the audio thread.
/// - Ends capture on `AVAudioEngineConfigurationChange` (AirPods connect/disconnect).
public actor AudioSession: AudioCapturing {
    public static let micSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    private let logger = DiagnosticLogger(category: "audio-session")

    private var engine: AVAudioEngine?
    private var ringBuffer: LockFreeAudioRingBuffer?
    private var consumerTask: Task<Void, Never>?
    private var configObserver: NSObjectProtocol?
    private var audioContinuation: AsyncStream<AudioChunk>.Continuation?
    private var levelContinuation: AsyncStream<Float>.Continuation?
    private var previouslyAuthorized = false
    private var routeID = UUID()

    public var isRunning: Bool {
        engine?.isRunning ?? false
    }

    public init() {}

    public func checkPermission() async -> MicDiagnostic {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            previouslyAuthorized = true
            return MicDiagnostic(
                status: .authorized,
                userMessage: "Microphone access is ready.",
                settingsURL: Self.micSettingsURL
            )
        case .notDetermined:
            return MicDiagnostic(
                status: .notDetermined,
                userMessage: "Allow microphone access to use voice and dictation.",
                settingsURL: Self.micSettingsURL
            )
        case .denied:
            let stale = previouslyAuthorized
            return MicDiagnostic(
                status: stale ? .staleGrant : .denied,
                userMessage: stale
                    ? "macOS blocked Rot's microphone access after a rebuild. Toggle Rot off and back on in System Settings → Privacy & Security → Microphone."
                    : "Allow Rot in System Settings → Privacy & Security → Microphone.",
                settingsURL: Self.micSettingsURL
            )
        case .restricted:
            return MicDiagnostic(
                status: .restricted,
                userMessage: "Microphone access is restricted by device policy on this Mac.",
                settingsURL: Self.micSettingsURL
            )
        @unknown default:
            return MicDiagnostic(
                status: .denied,
                userMessage: "Microphone access is unavailable.",
                settingsURL: Self.micSettingsURL
            )
        }
    }

    public func requestPermission() async -> MicDiagnostic {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        if granted {
            previouslyAuthorized = true
            return MicDiagnostic(
                status: .authorized,
                userMessage: "Microphone access is ready. Press your shortcut again to talk.",
                settingsURL: Self.micSettingsURL
            )
        }
        return await checkPermission()
    }

    public func startCapture(enableVoiceProcessing: Bool = false) async throws -> (audio: AsyncStream<AudioChunk>, levels: AsyncStream<Float>) {
        let diag = await checkPermission()
        guard diag.status == .authorized else {
            throw AppError(
                code: .permissionDenied,
                userMessage: diag.userMessage,
                technicalDetail: "mic_status=\(diag.status.rawValue)",
                suggestedAction: "Open System Settings → Privacy & Security → Microphone"
            )
        }

        await stopCapture()
        try Task.checkCancellation()

        let (audioStream, audioCont) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .bufferingNewest(512))
        let (levelStream, levelCont) = AsyncStream<Float>.makeStream(bufferingPolicy: .bufferingNewest(32))
        self.audioContinuation = audioCont
        self.levelContinuation = levelCont

        let ring = LockFreeAudioRingBuffer(capacity: 192_000) // ~4 s @ 48 kHz
        self.ringBuffer = ring

        let inputRate: Double
        do {
            inputRate = try installAndStartEngine(ring: ring, enableVoiceProcessing: enableVoiceProcessing)
        } catch {
            audioCont.finish()
            levelCont.finish()
            self.audioContinuation = nil
            self.levelContinuation = nil
            self.ringBuffer = nil
            throw AppError(
                code: .voiceFailed,
                userMessage: "Could not open the microphone. Check your audio input device.",
                technicalDetail: String(describing: type(of: error))
            )
        }

        // A new route may have a different sample rate. A fresh recording owns a fresh converter.
        let recording = UUID()
        routeID = recording
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.handleRouteChange(recording) }
        }

        let log = logger
        consumerTask = Task.detached(priority: .userInitiated) {
            await Self.runResamplingConsumer(
                ring: ring,
                inputRate: inputRate,
                audioCont: audioCont,
                levelCont: levelCont
            )
            log.info("audio_consumer_stopped")
        }

        logger.info("audio_capture_started", detail: "rate=\(Int(inputRate)) vp=\(enableVoiceProcessing)")
        return (audioStream, levelStream)
    }

    public func stopCapture() async {
        routeID = UUID()
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        consumerTask?.cancel()
        consumerTask = nil

        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
        }
        audioContinuation?.finish()
        audioContinuation = nil
        levelContinuation?.finish()
        levelContinuation = nil
        ringBuffer = nil
    }

    private func installAndStartEngine(ring: LockFreeAudioRingBuffer, enableVoiceProcessing: Bool) throws -> Double {
        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        if enableVoiceProcessing {
            try? input.setVoiceProcessingEnabled(true)
        }
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw AppError(
                code: .voiceFailed,
                userMessage: "No supported audio input format found.",
                technicalDetail: "ch=\(format.channelCount) rate=\(format.sampleRate)"
            )
        }

        // Real-time-safe tap: zero heap allocations, zero locks on macOS 15+.
        input.installTap(onBus: 0, bufferSize: 512, format: format) { pcm, _ in
            guard let ptr = pcm.floatChannelData?[0] else { return }
            ring.write(from: ptr, count: Int(pcm.frameLength), stride: pcm.stride)
        }

        do {
            try newEngine.start()
            self.engine = newEngine
            return format.sampleRate
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    private func handleRouteChange(_ recording: UUID) async {
        guard routeID == recording, engine != nil else { return }
        logger.warning("audio_route_changed")
        await stopCapture()
    }

    private static func runResamplingConsumer(
        ring: LockFreeAudioRingBuffer,
        inputRate: Double,
        audioCont: AsyncStream<AudioChunk>.Continuation,
        levelCont: AsyncStream<Float>.Continuation
    ) async {
        let frameCapacity = 2048
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: frameCapacity)
        defer { scratch.deallocate() }

        let targetRate: Double = 16_000
        let inFormat = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1)!
        let outFormat = AVAudioFormat(standardFormatWithSampleRate: targetRate, channels: 1)!
        let converter = AVAudioConverter(from: inFormat, to: outFormat)

        while !Task.isCancelled {
            let count = ring.read(into: scratch, maxCount: frameCapacity)
            if count == 0 {
                try? await Task.sleep(for: .milliseconds(12))
                continue
            }

            let rms = LockFreeAudioRingBuffer.computeRMS(scratch, count: count)
            levelCont.yield(min(1.0, rms * 8.0))

            let samples16k: [Float]
            if abs(inputRate - targetRate) < 1.0 || converter == nil {
                samples16k = Array(UnsafeBufferPointer(start: scratch, count: count))
            } else if let converter,
                      let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(count)) {
                inBuf.frameLength = AVAudioFrameCount(count)
                inBuf.floatChannelData![0].update(from: scratch, count: count)
                let outCap = AVAudioFrameCount(ceil(Double(count) * targetRate / inputRate) + 32)
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else { continue }
                var supplied = false
                var convError: NSError?
                converter.convert(to: outBuf, error: &convError) { _, outStatus in
                    if supplied {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    outStatus.pointee = .haveData
                    return inBuf
                }
                if convError != nil { continue }
                samples16k = Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: Int(outBuf.frameLength)))
            } else {
                continue
            }

            audioCont.yield(AudioChunk(
                samples: samples16k,
                sampleRate: targetRate,
                rms: rms,
                timestamp: ProcessInfo.processInfo.systemUptime
            ))
        }
    }
}
