import AppKit
import ApplicationServices
import RotBrain
import RotContext
import RotCore
import RotPlatform
import RotVision
import RotVoice
import Foundation

/// The user's blocked apps and sites, asked for each window that is about to be shown to a model.
public struct ScreenRules: Sendable {
    public let isAppBlocked: @Sendable (String) async -> Bool
    public let isSiteBlocked: @Sendable (String) async -> Bool
}

/// One of the other models a live session can use.
public struct LiveConnection: Sendable {
    public let model: @Sendable () -> any LiveModelStreaming
    public let builder: @Sendable () -> any ModelBuilding

    public init(model: @escaping @Sendable () -> any LiveModelStreaming, builder: @escaping @Sendable () -> any ModelBuilding) {
        self.model = model
        self.builder = builder
    }

    /// `geminiModel` designs the 3D objects. The conversation itself has only one model.
    public static func standard(_ brain: LiveBrain, secrets: any SecretStoring, geminiModel: String) -> LiveConnection? {
        switch brain {
        case .claude: return nil
        case .codex: return LiveConnection(model: { RelayLineSession<LiveDialect>.codex() }, builder: { RelayModelBuilder.codex() })
        case .gemini:
            let key: @Sendable () async throws -> String? = { try await secrets.get(account: ProviderDefaults.secretAccount(for: .gemini)!) }
            return LiveConnection(model: { GeminiLiveSession(key: key) }, builder: { RelayModelBuilder.gemini(model: geminiModel, key: key) })
        }
    }
}

/// Everything the runtime reaches outside itself for.
public struct RuntimeDependencies: Sendable {
    public var paths: StoragePaths
    public var secretStore: any SecretStoring
    public var settings: any SettingsStoring
    /// Overrides the network clients. Nil uses the real ones.
    public var brainClients: [ProviderKind: any BrainProviderClient]?
    /// Claude, kept open for a live session. Nil when this Mac doesn't have it.
    public var liveModel: (@Sendable () -> any LiveModelStreaming)?
    /// Claude designing 3D objects for the live session.
    public var modelBuilder: (@Sendable () -> any ModelBuilding)?
    /// Codex and Gemini, for people who choose one of those.
    public var otherBrain: @Sendable (LiveBrain, any SecretStoring, String) -> LiveConnection?
    public var vision: @Sendable (ScreenRules) -> any GroundingVision
    public var audio: any AudioCapturing
    public var stt: any STTEngine
    public var tts: any TTSEngine
    public var ambient: any AmbientContextProviding
    public var drive: DriveHardware?
    public var webSession: URLSession?
    public var skillDirectories: [URL]
    public var localModel: LocalModelLocation?
    /// Command-line assistants installed on this Mac.
    public var installedCLIs: @Sendable () -> [String]
    public var canCaptureScreen: @Sendable () -> Bool
    public var canControlMac: @Sendable () -> Bool
    /// Installs the global shortcut tap. Returns false without Input Monitoring or Accessibility.
    public var startInputTap: @Sendable (InputInterceptor) async -> Bool

    public static let startTap: @Sendable (InputInterceptor) async -> Bool = { (tap: InputInterceptor) async -> Bool in
        await tap.start()
    }

    public init(
        paths: StoragePaths = .resolved(),
        secretStore: any SecretStoring = KeychainVault(),
        settings: any SettingsStoring = DefaultsSettingsStore(),
        brainClients: [ProviderKind: any BrainProviderClient]? = nil,
        liveModel: (@Sendable () -> any LiveModelStreaming)? = nil,
        modelBuilder: (@Sendable () -> any ModelBuilding)? = nil,
        otherBrain: @escaping @Sendable (LiveBrain, any SecretStoring, String) -> LiveConnection? = {
            LiveConnection.standard($0, secrets: $1, geminiModel: $2)
        },
        vision: @escaping @Sendable (ScreenRules) -> any GroundingVision = { rules in
            VisionService(captureEngine: ScreenCaptureEngine(blocklistCheck: rules.isAppBlocked), siteCheck: rules.isSiteBlocked)
        },
        audio: any AudioCapturing = AudioSession(),
        stt: any STTEngine = AppleNativeSTTEngine(),
        tts: any TTSEngine = AppleEnhancedTTSEngine(),
        ambient: any AmbientContextProviding = MacOSAmbientContextProvider(),
        drive: DriveHardware? = nil,
        webSession: URLSession? = nil,
        skillDirectories: [URL] = [],
        localModel: LocalModelLocation? = nil,
        installedCLIs: @escaping @Sendable () -> [String] = {
            [(CLIBridgeEngine.claude, "Claude CLI"), (.codex, "Codex CLI")]
                .filter { CLIBridgeClient(engine: $0.0).resolveExecutable() != nil }.map(\.1)
        },
        canCaptureScreen: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
        canControlMac: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() },
        startInputTap: @escaping @Sendable (InputInterceptor) async -> Bool = Self.startTap
    ) {
        self.paths = paths
        self.secretStore = secretStore
        self.settings = settings
        self.brainClients = brainClients
        self.liveModel = liveModel
        self.modelBuilder = modelBuilder
        self.otherBrain = otherBrain
        self.vision = vision
        self.audio = audio
        self.stt = stt
        self.tts = tts
        self.ambient = ambient
        self.drive = BuildFeatures.drive ? (drive ?? DriveHardware()) : nil
        self.webSession = webSession
        self.skillDirectories = skillDirectories
        self.localModel = localModel
        self.installedCLIs = installedCLIs
        self.canCaptureScreen = canCaptureScreen
        self.canControlMac = canControlMac
        self.startInputTap = startInputTap
    }
}

/// Where the optional on-device model worker lives. Absent when it isn't installed on this Mac.
public struct LocalModelLocation: Sendable, Equatable, Codable {
    public let python: String
    public let sidecarDirectory: String

    public init(python: String, sidecarDirectory: String) {
        self.python = python
        self.sidecarDirectory = sidecarDirectory
    }

    /// Written into the app by Scripts/build-app.sh when the worker's Python environment exists.
    public static func bundled(in bundle: Bundle = .main) -> LocalModelLocation? {
        guard let url = bundle.url(forResource: "local-model", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let location = try? JSONDecoder().decode(LocalModelLocation.self, from: data),
              FileManager.default.isExecutableFile(atPath: location.python) else { return nil }
        return location
    }
}
