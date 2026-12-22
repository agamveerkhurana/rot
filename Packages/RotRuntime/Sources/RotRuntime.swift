import AppKit
import RotBrain
import RotContext
import RotCore
import RotDrive
import RotPlatform
import RotUI
import RotVision
import RotVoice
import Combine
import Foundation

/// The running app: owns every service and the paths between them.
@MainActor
public final class RotRuntime {
    public let ui: RotUICoordinator
    public let bus: EventBus
    public let brain: BrainService
    public let memory: MemoryStore
    public let voice: VoiceCoordinator
    public let interceptor: InputInterceptor
    public let consent: ConsentBroker
    public let sessionId = "chat-\(UUID().uuidString.lowercased())"

    let deps: RuntimeDependencies
    let vision: any GroundingVision
    let assembler: ContextAssembler
    let documents: DocumentVault
    let scheduler: JobScheduler
    let skills: SkillsRegistry
    let logger = DiagnosticLogger(category: "runtime")
    private let refiner: PointRefiner
    private let sidecar: SidecarSupervisor?
    private var tracker: AnchorTracker
    private var clearingScreen: Task<Void, Never>?
    private var cachedSource: (origin: AmbientOrigin, frame: CaptureEnvelope)?
    private var rulesReady = false
    /// Whether the session that a changed setting ended was muted.
    private var reopensLive: Bool?
    private var dictation: (turn: TurnID, target: DictationTarget?, origin: AmbientOrigin?)?
    private var startingVoice: Task<Void, Never>?

    var settings: SettingsSnapshot
    private var subscriptions = Set<AnyCancellable>()
    private var listeners: [Task<Void, Never>] = []
    private var preparing: Task<Void, Never>?
    private var applyingSettings: Task<Void, Never>?
    private var trackingTask: Task<Void, Never>?
    private var attachments: [String: IndexedDocument] = [:]
    private var attachedPaths: [String] { attachments.values.map(\.path).sorted() }
    private var documentRevisions: [String: String] { attachments.mapValues(\.sha256) }
    private var indexingFiles = 0
    private var selectionOwner: TurnID?
    private var expectedTurnID: TurnID?
    private var currentTurn: (id: TurnID, screen: ScreenContextMode, question: String, privacy: PrivacyMode, origin: AmbientOrigin?, route: TurnRoute?)?
    private let research: WebResearchService
    private var forgetting = false
    private var inputTapRunning = false
    private var savingAnswer: Task<Void, Never>?

    // Drive
    private var offeredDrive: (goal: String, requestId: String?)?
    var driveTask: Task<Void, Never>?
    private var activeDrive: DriveRun?
    private(set) lazy var live = LiveController(runtime: self)

    private var notch: NotchViewModel { ui.notch.viewModel }

    public init(_ deps: RuntimeDependencies, consent: ConsentBroker = ConsentBroker()) throws {
        let loadedSettings = try deps.settings.load() ?? SettingsSnapshot()
        self.deps = deps
        try deps.paths.ensureDirectories()
        let database = try SQLiteDatabase(url: deps.paths.databaseURL)
        let bus = EventBus(maxCriticalHistory: 0)
        let memory = MemoryStore(database: database)
        let vision = deps.vision(ScreenRules(
            isAppBlocked: { await memory.isAppBlocked(bundleId: $0) }, isSiteBlocked: { await memory.isURLBlocked($0) }
        ))
        let refiner = PointRefiner(vision: vision)
        let interceptor = InputInterceptor()
        let research = WebResearchService(secretStore: deps.secretStore, session: deps.webSession)

        self.research = research
        var clients = deps.brainClients
        var sidecar: SidecarSupervisor?
        if clients == nil {
            clients = BrainService.networkClients()
            if let local = deps.localModel {
                let socket = deps.paths.sidecarSocketURL
                let supervisor = SidecarSupervisor(config: SidecarConfig(
                    executablePath: local.python,
                    arguments: ["-m", "rot_mlx", "--protocol-version", "1", "--socket", socket.path, "--idle-unload-seconds", "300"],
                    environment: ["PYTHONPATH": local.sidecarDirectory, "HF_HUB_OFFLINE": "1"],
                    socketURL: socket
                ))
                sidecar = supervisor
                clients?[.localMLX] = LocalMLXSidecarClient(
                    transport: UnixSocketSidecarTransport(supervisor: supervisor, socketURL: socket)
                )
            }
        }

        let wiring = LateWiring()
        let brain = BrainService(
            eventBus: bus,
            secretStore: deps.secretStore,
            clients: clients,
            consentHandler: { await consent.decision(for: $0, present: $1) },
            onWebResearch: { query, _, turnId in
                await wiring.runtime?.webResults(for: query, turnId: turnId, using: research) ?? .cancelled
            },
            onRoute: { route in
                await wiring.runtime?.bind(route) ?? false
            },
            cliAccountRevision: { CLIAccount.revision(for: $0) },
            historyProvider: { request, scope, local in
                await wiring.runtime?.history(for: request, scope: scope, local: local)
            },
            validateScreen: { route in
                await wiring.runtime?.validateScreen(route) ?? false
            },
            onCompleted: { route, answer in
                await wiring.runtime?.saveCompleted(route, answer: answer)
            },
            refineMarks: { marks, request, route in
                guard let brain = wiring.brain else { return marks }
                return await refiner.refine(marks, request: request, route: route, brain: brain)
            }
        )
        wiring.brain = brain

        self.bus = bus
        self.memory = memory
        self.vision = vision
        self.tracker = vision.makeTracker()
        self.refiner = refiner
        self.consent = consent
        self.interceptor = interceptor
        self.brain = brain
        self.sidecar = sidecar
        self.documents = DocumentVault(database: database)
        self.scheduler = JobScheduler(database: database)
        self.assembler = ContextAssembler(memory: memory, documents: documents, ambientProvider: deps.ambient)
        self.skills = SkillsRegistry(directories: deps.skillDirectories)
        self.voice = VoiceCoordinator(
            audioCapture: deps.audio,
            sttEngine: deps.stt,
            ttsEngine: deps.tts,
            interceptor: interceptor.scoped("voice"),
            onTranscriptSubmitted: { mode, text, turnId in
                await wiring.runtime?.heard(text, mode: mode, turnId: turnId)
            }
        )
        self.ui = RotUICoordinator(
            eventSubscriber: bus,
            inputInterceptor: interceptor.scoped("notch"),
            secretStore: deps.secretStore
        )
        self.settings = loadedSettings
        if !BuildFeatures.drive { settings.driveEnabled = false }
        wiring.runtime = self

        ui.settings.model.restore(settings)
        connectUI()
    }

    // MARK: - Lifecycle

    private var storageReady = false

    @discardableResult public func start() async -> Bool {
        do {
            try await memory.ensureSchema()
            _ = try await memory.listBlocklist()
            _ = try await scheduler.recoverOrphanedRuns()
        } catch {
            logger.error("storage.unavailable", detail: String(describing: type(of: error)))
            return false
        }
        storageReady = true
        await ui.settings.model.refreshKeyStatus()
        connectWhatIsInstalled()
        await voice.attachLifecycleHandlers(sessionId: sessionId)
        await applySettings(previous: nil)
        let installed = (try? await skills.reload()) ?? []
        ui.settings.model.installedSkills = installed.map { SkillSummary(id: $0.id, description: $0.description) }
        ui.settings.model.signingHealth = SigningHealth.describe()
        listen()
        if settings.screenContext != .off, deps.canCaptureScreen() { await vision.warmUp() }
        await startInputTapIfAllowed()
        if !settings.onboardingComplete, !RotWindowPolicy.isHeadless {
            ui.settings.showOnboarding()
        }
        return true
    }

    /// Switches on the CLIs and local model the first time they are found. The privacy setting still decides what may leave the Mac.
    private func connectWhatIsInstalled() {
        let model = ui.settings.model
        let clis = deps.installedCLIs()
        model.hasTranscriber = deps.stt is ParakeetSTTEngine
        if deps.tts is NaturalTTSEngine { model.naturalVoices = NaturalVoice.voices }
        model.onPreviewVoice = { [weak self] in
            guard let self else { return }
            let name = self.ui.settings.model.voiceName, speed = self.ui.settings.model.speechSpeed
            Task { [tts = self.deps.tts] in
                try? await tts.speak(text: "Hi, I'm Rot. This is how I sound.", preset: VoicePreset(id: name, name: name),
                                     speed: speed, languageCode: nil, onWordCue: nil)
            }
        }
        model.availableConnections = clis + (deps.localModel == nil ? [] : ["local model"])
        guard model.foundConnections != true, !model.availableConnections.isEmpty else { return }
        if !clis.isEmpty {
            model.cliBridgeEnabled = true
        }
        if deps.localModel != nil { model.localMLXEnabled = true }
        model.foundConnections = true
        if clis.contains(LiveBrain.codex.connection!), !clis.contains(LiveBrain.claude.connection!) { model.liveBrain = .codex }
        settings = model.snapshot
        deps.settings.save(settings)
        logger.info("connections.found", detail: model.availableConnections.joined(separator: ","))
    }

    public func shutDown() async {
        startingVoice?.cancel()
        dictation = nil
        driveTask?.cancel()
        await activeDrive?.coordinator.stop()
        live.close()
        live.object.close()
        await live.finishClosing()
        preparing?.cancel()
        clearScreen(paused: false)
        await clearingScreen?.value
        listeners.forEach { $0.cancel() }
        // Quitting right after an answer must not lose it.
        await consent.revokeSessionGrants()
        if let turn = currentTurn?.id { await brain.cancel(turnId: turn) }
        await savingAnswer?.value
        await voice.cancel()
        await voice.detachLifecycleHandlers()
        await interceptor.stop()
        await brain.discardPrepared()
        await sidecar?.stop()
        ui.stop()
    }

    /// Opening the app brings up Rot and its settings. Closing the settings leaves Rot as it is.
    public func showApp() {
        if !live.isOpen, canGoLive { goLive() }
        ui.settings.showSettings()
    }

    private func prepareFrontApp() async {
        guard notch.screenContext != .off, let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
              !(await memory.isAppBlocked(bundleId: bundle)) else { return }
        await vision.appCameToFront(app.processIdentifier)
    }

    private func listen() {
        let events = bus, session = sessionId, voice = voice, keys = interceptor
        listeners = [
            Task { [weak self] in
                let center = NSWorkspace.shared.notificationCenter
                // The app that is already in front never announces itself.
                await self?.prepareFrontApp()
                for await _ in center.notifications(named: NSWorkspace.didActivateApplicationNotification).map({ _ in () }) {
                    guard let self else { return }
                    await self.prepareFrontApp()
                }
            },
            Task { [weak self] in
                // One subscription for both, so the interface has each event before the voice acts on it.
                for await envelope in await events.subscribe(sessionId: BuildFeatures.drive ? nil : session) {
                    guard let self else { return }
                    // The live session shows its own progress. The panel is only for what was asked in the panel.
                    guard envelope.sessionId == session || envelope.sessionId == "drive" else { continue }
                    if envelope.sessionId == session {
                        guard let id = envelope.turnId, id == self.expectedTurnID else { continue }
                        switch envelope.event {
                        case .turnEnd, .turnCancelled, .turnError:
                            self.consumeSelection()
                            self.expectedTurnID = nil
                            // Offering to take control is the whole answer, so its card outlives the reply.
                            if case .turnEnd = envelope.event, let offer = self.offeredDrive?.requestId,
                               offer == self.notch.activeConsent?.id { break }
                            self.notch.activeConsent = nil
                        default: break
                        }
                    }
                    self.ui.handle(envelope)
                    if envelope.sessionId == session {
                        self.handle(envelope)
                        await voice.handleEvent(envelope)
                    }
                }
            },
            Task { [weak self] in
                for await snapshot in await voice.snapshots() { self?.show(snapshot) }
            },
            Task { [weak self] in
                for await key in await keys.hotkeyStream() { await self?.handle(key) }
            },
            Task { [weak self] in
                // macOS does not announce new grants, so look for one until the shortcut works.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(4))
                    guard let self, !Task.isCancelled else { return }
                    if !self.inputTapRunning { await self.startInputTapIfAllowed() }
                }
            }
        ]
    }

    @discardableResult
    private func startInputTapIfAllowed() async -> Bool {
        inputTapRunning = await deps.startInputTap(interceptor)
        return inputTapRunning
    }

    // MARK: - Asking

    /// Answers one typed or spoken question.
    public func ask(_ prompt: String, turnId: TurnID = .new()) {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard storageReady, !text.isEmpty, !forgetting else { return }

        // Two things at once would fight over the notch and the screen.
        stopDrive()
        // A new question must see even an edit made inside the save debounce.
        settingsChanged()
        consumeSelection()
        preparing?.cancel()
        if let old = currentTurn?.id { Task { await brain.cancel(turnId: old) } }
        currentTurn = nil
        expectedTurnID = turnId
        notch.activeConsent = nil
        if indexingFiles > 0 {
            fail(AppError(code: .invalidInput, userMessage: "Wait for attached files to finish indexing, then ask again."), turnId: turnId)
            return
        }
        if ToolRouter.evaluateTier0(prompt: text).driveRequested, !BuildFeatures.drive || !settings.driveEnabled {
            fail(BuildFeatures.driveUnavailable, turnId: turnId)
            return
        }
        offeredDrive = nil
        if !attachments.isEmpty { selectionOwner = turnId }
        preparing = Task { await prepareAndSubmit(text, turnId: turnId) }
    }

    private func prepareAndSubmit(_ prompt: String, turnId: TurnID) async {
        await applyingSettings?.value
        await clearingScreen?.value
        guard !Task.isCancelled, expectedTurnID == turnId else { return }
        let settings = settings
        let (question, skill) = await splitSkill(from: prompt)
        guard !Task.isCancelled else { return }
        let privacy: PrivacyMode
        let tier0 = ToolRouter.evaluateTier0(prompt: question)
        if tier0.driveRequested && !BuildFeatures.drive {
            fail(BuildFeatures.driveUnavailable, turnId: turnId)
            return
        }
        privacy = tier0.forcedLocalOnly ? .localOnly : settings.privacyMode
        if tier0.role == .research && privacy == .localOnly {
            fail(AppError(code: .privacyBlocked, userMessage: "Web research is unavailable in Local Only."), turnId: turnId)
            return
        }
        let files = attachedPaths, revisions = documentRevisions
        stopTracking()
        var sources: [String] = []
        let asked = ContinuousClock.now
        var mode = notch.screenContext
        // Nothing can answer, so there is no reason to look at the screen.
        if privacy == .localOnly, !settings.localMLXEnabled || deps.localModel == nil && deps.brainClients == nil {
            mode = .off
        }
        var frame: CapturedFrame?
        var origin: AmbientOrigin?
        var elements: [GroundCandidate] = []
        let screenNotAllowed = mode != .off && !deps.canCaptureScreen()
        var paused = false
        var pauseReason = "The app or page in front is blocked, or could not be checked."
        if mode != .off {
            // A title or tab can change mid-look, so look twice before giving up.
            for attempt in 1...2 where !screenNotAllowed && rulesReady && frame == nil {
                // A window that is still opening changes size for about a third of a second.
                if attempt > 1 { try? await Task.sleep(for: .milliseconds(400)) }
                guard let source = await assembler.approvedOrigin() else {
                    pauseReason = "The app or page in front is blocked, or could not be identified."
                    logger.warning("capture.no_source", detail: "attempt=\(attempt)")
                    continue
                }
                guard !Task.isCancelled, mode != .cached || cachedSource?.origin.isSamePlace(as: source) == true else { break }
                do {
                    let captured = try await vision.capture(displayId: nil, mode: mode, origin: source)
                    guard !Task.isCancelled else { return }
                    if source.bundleId == captured.envelope.bundleId, await vision.isCurrent(captured.envelope, origin: source),
                       mode != .cached || cachedSource?.frame == captured.envelope {
                        frame = captured
                        origin = source
                    } else {
                        pauseReason = "The window changed while Rot was looking at it."
                        logger.warning("capture.changed", detail: "attempt=\(attempt)")
                    }
                } catch {
                    let reason = (error as? AppError)?.userMessage ?? String(describing: type(of: error))
                    pauseReason = reason
                    logger.warning("capture.failed", detail: "attempt=\(attempt) \(reason)")
                }
            }
            guard !Task.isCancelled else { return }
            if frame == nil {
                paused = !screenNotAllowed
                mode = .off
            }
        }

        var context = ""
        do {
            guard try await documents.matches(Array(attachments.values)) else { throw Self.changedAttachment }
            let result = try await assembler.assembleDetailed(
                query: question,
                conversationId: sessionId,
                screenContext: mode,
                attachedDocumentPaths: files, documentRevisions: revisions,
                ocrSummary: frame?.ocrSummary, includeHistory: false, expectedOrigin: origin
            )
            guard !Task.isCancelled else { return }
            if result.context.redactedSensitiveApp {
                paused = true
                frame = nil
                mode = .off
            }
            sources = result.context.includedSources
            context = result.context.fencedUntrustedContext
            showContext(result.context)
        } catch {
            guard !Task.isCancelled else { return }
            if !files.isEmpty {
                clearScreen(paused: mode != .off)
                fail(Self.changedAttachment, turnId: turnId)
                return
            }
            paused = mode != .off
            frame = nil
            mode = .off
            logger.warning("context.failed", detail: String(describing: type(of: error)))
        }
        if paused || screenNotAllowed {
            origin = nil
            clearScreen(paused: paused)
            if paused { context += "\n[Rot status] Screen access is paused for this question, although Screen is not set to Off. You cannot see the screen. "
                + "Reason: \(pauseReason) Tell the user that reason. Do not tell the user to change the Screen setting." }
        }
        if let frame, let origin {
            let bundle = await vision.prepareGroundingBundle(query: question, for: frame)
            guard !Task.isCancelled, expectedTurnID == turnId else { return }
            guard let bundle, bundle.envelope == frame.envelope else {
                clearScreen(paused: true)
                fail(AppError(code: .privacyBlocked, userMessage: "The screen changed. Ask again or choose Screen Off."), turnId: turnId)
                return
            }
            cachedSource = (origin, frame.envelope)
            await refiner.remember(.init(frame: frame, candidates: bundle.candidates), for: turnId)
            elements = Array(bundle.candidates.prefix(220))
        }
        if paused && notch.screenContext == .cached {
            context += "\n[Rot status] No matching cached picture. Ask the user to choose Current for a fresh capture."
        }
        if notch.screenContext == .off {
            context += "\n[Rot status] The Screen setting is Off, so you cannot see the screen. If the question is about the screen, "
                + "tell the user to open Quick Actions (⌘K in Rot) and set Screen to Current."
        }
        if screenNotAllowed {
            context += "\n\n[Rot status] You cannot see the screen because macOS Screen Recording is off for Rot. "
                + "If the question is about the screen, say so and tell the user to turn it on in "
                + "System Settings, Privacy & Security, Screen & System Audio Recording, then reopen Rot."
        }
        guard !Task.isCancelled else { return }

        logger.info("ask.ready", detail: "ms=\(Int(asked.duration(to: .now) / .milliseconds(1))) screen=\(frame != nil)")
        currentTurn = (turnId, mode, question, privacy, origin, nil)
        let request = BrainTurnRequest(
            turnId: turnId,
            sessionId: sessionId,
            prompt: question,
            screenContext: mode,
            privacyMode: privacy,
            frameEnvelope: frame?.envelope,
            imageData: frame?.jpegData,
            imageMimeType: frame == nil ? nil : "image/jpeg",
            attachedDocumentPaths: files, documentRevisions: revisions, contextSources: sources,
            skillId: skill?.id,
            driveAvailable: settings.driveEnabled && mode != .off,
            contextBlock: context.isEmpty ? nil : context,
            screenElements: elements,
            skillInstructions: skill?.body
        )
        do {
            _ = try await brain.submitTurn(request)
        } catch {
            fail((error as? AppError) ?? AppError(code: .internalError, userMessage: "That didn't work. Try again."), turnId: turnId)
            return
        }
    }

    /// Invalidate UI and ownership synchronously. Future captures wait for cache eviction.
    private func clearScreen(paused: Bool) {
        cachedSource = nil
        stopTracking()
        notch.whatRotSees = WhatRotSeesSummary(
            attachedFiles: attachedPaths.map { ($0 as NSString).lastPathComponent }, redactedSensitiveApp: paused)
        let previous = clearingScreen
        clearingScreen = Task { [vision, refiner, assembler, sessionId] in
            await previous?.value
            await refiner.clear()
            await assembler.browserPages.clear(for: sessionId)
            await vision.forgetFrames()
        }
    }

    private func validateScreen(_ route: TurnRoute) async -> Bool {
        guard let frame = route.frame else { return true }
        let isCurrent = currentTurn?.route == route && expectedTurnID == route.turnID
        guard isCurrent, !Task.isCancelled, notch.screenContext != .off else { return false }
        let expected = currentTurn?.origin
        let actual = rulesReady && deps.canCaptureScreen() ? await assembler.approvedOrigin() : nil
        guard !Task.isCancelled, currentTurn?.route == route, expectedTurnID == route.turnID else { return false }
        guard let actual, actual.isSamePlace(as: expected), actual.bundleId == frame.bundleId,
              await vision.isCurrent(frame, origin: actual), !Task.isCancelled,
              currentTurn?.route == route, expectedTurnID == route.turnID else {
            if expectedTurnID == route.turnID {
                clearScreen(paused: true)
                await clearingScreen?.value
            }
            return false
        }
        return true
    }

    private static let changedAttachment = AppError(code: .privacyBlocked,
        userMessage: "An attachment changed or could not be verified. Attach it again before asking.")

    private func bind(_ route: TurnRoute) async -> Bool {
        guard (try? await documents.matches(Array(attachments.values))) == true, !Task.isCancelled,
              let turn = currentTurn, turn.id == route.turnID, expectedTurnID == route.turnID,
              route.sessionID == sessionId, route.documentRevisions == documentRevisions, indexingFiles == 0,
              route.privacy == .localOnly || (route.privacy == turn.privacy && settings.privacyMode == turn.privacy)
        else { return false }
        currentTurn?.route = route
        return true
    }

    private func splitSkill(from prompt: String) async -> (String, SkillDefinition?) {
        guard prompt.hasPrefix("/"), let name = prompt.dropFirst().split(whereSeparator: \.isWhitespace).first,
              let skill = await skills.skill(id: name.lowercased()) else { return (prompt, nil) }
        let rest = prompt.dropFirst(1 + name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return (rest.isEmpty ? skill.description : rest, skill)
    }

    private func history(for request: BrainTurnRequest, scope: String, local: Bool) async -> String? {
        await savingAnswer?.value
        guard expectedTurnID == request.turnId, !Task.isCancelled else { return nil }
        let text = (try? await memory.history(conversationId: sessionId, scope: scope,
            local: local, screen: request.screenContext)) ?? ""
        return text.isEmpty ? nil : text
    }

    private func showContext(_ context: AssembledContext) {
        let app = context.activeAppBundleId.flatMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).first?.localizedName ?? $0
        }
        notch.whatRotSees = WhatRotSeesSummary(
            activeAppName: app,
            windowTitle: context.activeWindowTitle,
            browserURL: context.browserURL,
            selectedTextPreview: context.selectedText.map { String($0.prefix(120)) },
            attachedFiles: attachedPaths.map { ($0 as NSString).lastPathComponent },
            redactedSensitiveApp: context.redactedSensitiveApp
        )
    }

    private func fail(_ error: AppError, turnId: TurnID) {
        Task { await bus.publish(sessionId: sessionId, turnId: turnId, event: .turnError(error)) }
    }

    func cancelCurrentTurn(answerOnly: Bool = false) {
        consumeSelection()
        preparing?.cancel()
        let turn = expectedTurnID ?? currentTurn?.id
        expectedTurnID = nil
        notch.activeConsent = nil
        if notch.mode == .consent || notch.mode == .thinking { notch.collapse() }
        notch.isTurnActive = false
        currentTurn = nil
        Task {
            if answerOnly {
                if let turn { await voice.cancelAnswer(ownedBy: turn) }
            } else {
                await voice.cancel()
            }
            if let turn { await brain.cancel(turnId: turn) }
        }
    }

    func webResults(for query: String, turnId: TurnID, using research: WebResearchService) async -> WebResearchResult {
        guard expectedTurnID == turnId, let route = currentTurn?.route, route.turnID == turnId, route.privacy != .localOnly,
              settings.privacyMode == route.privacy, !Task.isCancelled else { return .cancelled }
        var selected: (WebSearchBackend, String)?
        do {
            for backend in [WebSearchBackend.tavily, .brave, .exa, .perplexity] {
                if let key = try await deps.secretStore.get(account: WebResearchService.keychainAccount(for: backend)),
                   !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    selected = (backend, SessionIdentity.tag(key))
                    break
                }
            }
        } catch { return .unavailable }
        guard currentTurn?.route == route, !Task.isCancelled else { return .cancelled }
        guard let (backend, revision) = selected else { return .unavailable }
        if route.privacy == .perTurnConfirm {
            // A new query goes to a separate service and always needs its own approval.
            let request = ConsentRequest(
                turnId: turnId, kind: .cloudShare, destination: "\(backend.rawValue) web search",
                payloadSummary: "Search the web for “\(query)”", riskTier: .t1Reversible, includesScreen: false
            )
            let answer = await consent.decision(for: request) { [bus, sessionId] in
                await bus.publish(sessionId: sessionId, turnId: turnId, event: .consentRequest(request))
            }
            guard request.expiresAt > Date() else { return .expired }
            guard answer == .allowOnce else { return .denied }
        }
        guard await validateScreen(route), currentTurn?.route == route, settings.privacyMode == route.privacy, !Task.isCancelled else { return .cancelled }
        do {
            return .results(try await research.search(query: query, backend: backend, expectedCredential: revision).map(\.citation))
        } catch {
            logger.warning("research.failed", detail: String(describing: type(of: error)))
            return Task.isCancelled ? .cancelled : .unavailable
        }
    }

    // MARK: - Events

    private func handle(_ envelope: EventEnvelope) {
        switch envelope.event {
        case .toolCall(let call) where BuildFeatures.drive && call.name == "drive_desktop":
            let goal = call.arguments.objectValue?["goal"]?.stringValue ?? ""
            offeredDrive = goal.isEmpty ? nil : (goal, nil)
        case .consentRequest(let request) where BuildFeatures.drive && request.kind == .driveAction && offeredDrive?.requestId == nil:
            offeredDrive?.requestId = request.id
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, request.expiresAt.timeIntervalSinceNow)))
                self?.notch.resolveConsent(.deny, id: request.id)
            }
        case .drawMark(let mark):
            guard let origin = currentTurn?.origin, currentTurn?.screen == .current else { return }
            let owner = tracker
            Task { await follow(mark, owner: owner, origin: origin) }
        default:
            break
        }
    }

    private func saveCompleted(_ route: TurnRoute, answer: String) {
        guard !forgetting, !Task.isCancelled, let turn = currentTurn, turn.route == route,
              turn.id == expectedTurnID else { return }
        let previous = savingAnswer
        let generation = memory.database.memoryGeneration
        savingAnswer = Task { [memory, sessionId, logger] in
            await previous?.value
            do {
                try await memory.recordExchange(conversationId: sessionId, question: turn.question,
                    answer: answer, screen: turn.screen, local: route.privacy == .localOnly,
                    scope: route.historyScope, modelID: route.modelID, generation: generation)
            } catch is CancellationError {
            } catch {
                logger.warning("memory.write_failed", detail: String(describing: type(of: error)))
            }
        }
    }

    // MARK: - Voice

    private func handle(_ key: HotkeyEvent) async {
        switch key {
        case .askTapped, .askHandsFreeToggle: if live.isOpen { live.shortcut() } else { goLive() }
        case .askPressed:
            guard canGoLive else { return startVoice(.ask) }
            if live.isOpen { live.interrupt() } else { goLive() }
            await live.setMuted(false)
        case .askReleased: if live.isOpen { live.flush() } else { await releaseVoice() }
        case .dictatePressed:
            // One microphone. The live session stays open and quiet while the user dictates.
            await live.setMuted(true)
            startVoice(.dictate)
        case .dictateReleased: await releaseVoice()
        case .dictateHandsFreeToggle:
            await live.setMuted(true)
            await toggleListening(.dictate)
        case .textMode: goLive(typing: true)
        case .escapePressed: live.escape()
        case .escapeDoublePressed: live.close()
        case .askArming, .askArmCancelled: break
        }
    }

    private func startVoice(_ mode: VoiceMode) {
        startingVoice?.cancel()
        let target = mode == .dictate && notch.screenContext != .off ? DictationTarget.focused() : nil
        startingVoice = Task { await listenFor(mode, target: target) }
    }

    private func releaseVoice() async {
        startingVoice?.cancel()
        startingVoice = nil
        await voice.stopListening()
    }

    private func toggleListening(_ mode: VoiceMode) async {
        let state = await voice.state
        if state == .listening || state == .arming { await releaseVoice() } else { startVoice(mode) }
    }

    private func listenFor(_ mode: VoiceMode, target: DictationTarget?) async {
        guard driveTask == nil, !Task.isCancelled, !forgetting else { return }
        let id = TurnID.new()
        let source = target == nil ? nil : await assembler.approvedOrigin()
        guard !Task.isCancelled else { return }
        dictation = mode == .dictate ? (id, target, source) : nil
        if !settings.bargeInEnabled, await voice.state == .speaking { return }
        if mode == .ask { prepareToAnswer() }
        do {
            try Task.checkCancellation()
            try await voice.startListening(mode: mode, turnId: id)
            guard !Task.isCancelled, await voice.state == .listening else { return }
            if settings.soundEffectsEnabled, !RotWindowPolicy.isHeadless { NSSound(named: "Tink")?.play() }
        } catch {
            if dictation?.turn == id { dictation = nil }
            guard !Task.isCancelled else { return }
            if await deps.audio.checkPermission().status == .notDetermined {
                // First use: this is the moment the user asked to talk, so let macOS ask.
                let answer = await deps.audio.requestPermission()
                showVoiceProblem(answer.userMessage)
            } else {
                showVoiceProblem((error as? AppError)?.userMessage ?? "The microphone didn't start. Try again.")
            }
        }
    }

    /// The user is about to ask something, so use the time they spend saying or typing it.
    private func prepareToAnswer() {
        let screen = notch.screenContext != .off && deps.canCaptureScreen()
        let drive = settings.driveEnabled && notch.screenContext != .off, privacy = settings.privacyMode
        Task { await brain.prepare(screenAttached: screen, driveAvailable: drive, privacyMode: privacy) }
    }

    private func showVoiceProblem(_ message: String) {
        notch.activeError = AppError(code: .voiceFailed, userMessage: message)
        notch.transition(to: .error)
    }

    private func show(_ snapshot: VoiceSnapshot) {
        notch.partialTranscript = snapshot.partialTranscript
        notch.rmsLevel = Double(snapshot.level)
        if snapshot.state != .listening, ui.statusItem.currentStatus == .listening {
            ui.statusItem.update(status: .idle, privacyMode: settings.privacyMode)
            ui.overlay.setAmbientState(.idle)
        }
        switch snapshot.state {
        case .listening:
            if notch.mode != .listening { notch.transition(to: .listening) }
            ui.overlay.setAmbientState(.listening, rmsLevel: Double(snapshot.level))
            ui.statusItem.update(status: .listening, privacyMode: settings.privacyMode)
        case .idle:
            if notch.mode == .listening { notch.collapse() }
        case .error where notch.mode == .listening:
            showVoiceProblem("I couldn't hear that. Try again.")
        case .arming, .transcribing, .thinking, .speaking, .error:
            break
        }
    }

    func heard(_ text: String, mode: VoiceMode, turnId: TurnID) async {
        switch mode {
        case .ask, .command:
            notch.messages.append(ChatMessageItem(role: .user, text: text))
            ask(text, turnId: turnId)
        case .dictate:
            guard let pending = dictation, pending.turn == turnId else { return }
            var current: DictationTarget?
            if let source = pending.origin, let target = pending.target, rulesReady,
               source.bundleId == target.bundleID, source.processID == target.pid, notch.screenContext != .off,
               await assembler.approvedOrigin()?.isSamePlace(as: source) == true {
                current = DictationTarget.focused()
            }
            guard dictation?.turn == turnId, !Task.isCancelled, !forgetting else { return }
            dictation = nil
            if pending.target?.insert(text, matching: current) == true { return }
            reviewDictation(text)
        }
    }

    func reviewDictation(_ text: String) {
        guard !text.isEmpty, !forgetting else { return }
        notch.dictationReview = text
        notch.transition(to: .drawer)
        ui.notch.show(focusInput: false)
    }

    // MARK: - Marks that follow their window

    func stopTracking() {
        trackingTask?.cancel()
        trackingTask = nil
        tracker = vision.makeTracker()
        ui.overlay.hideAll()
    }

    private func follow(_ mark: DrawMark, owner: AnchorTracker, origin: AmbientOrigin) async {
        guard owner === tracker, let frame = await refiner.frame(for: mark.turnId),
              frame.envelope.displayId == mark.displayId, 
              let master = await vision.keyframe(for: mark.displayId), master.envelope == frame.envelope,
              owner === tracker else { return }
        // A mark on the Dock, the menu bar or the desktop belongs to no window and stays where it is.
        let window = master.window(at: mark.anchor)
        let rect = mark.rect ?? .clamped(x: mark.anchor.x - 0.01, y: mark.anchor.y - 0.01, width: 0.02, height: 0.02)
        await owner.track(anchor: TrackedAnchor(mark: mark, displayId: mark.displayId, windowId: window?.windowId,
            ownerPid: window?.ownerPid, windowFrameCG: window?.frameCG,
            initialRect: rect), keyframe: master)
        guard owner === tracker, trackingTask == nil else { return }
        trackingTask = Task { await keepMarksAttached(owner, frame: frame.envelope, origin: origin) }
    }

    private func keepMarksAttached(_ owner: AnchorTracker, frame: CaptureEnvelope, origin: AmbientOrigin) async {
        defer {
            if owner === tracker {
                trackingTask = nil
                if !Task.isCancelled { ui.overlay.replaceMarks([], on: frame.displayId) }
            }
        }
        let displayId = frame.displayId
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        var tick = 0, unknown = 0
        while !Task.isCancelled, .now < deadline {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { break }
            let anchors = await owner.currentAnchors()
            guard !anchors.isEmpty, !ui.overlay.marks(on: displayId).isEmpty, owner === tracker else { break }
            tick += 1
            var moved = !(await owner.updateWithoutPixels(displayFrameCG: CGDisplayBounds(displayId))).isEmpty
            if tick % 3 == 0 {
                guard notch.screenContext == .current, deps.canCaptureScreen() else { break }
                let place = await assembler.approvedOrigin()
                guard owner === tracker, !Task.isCancelled else { break }
                // Another app or page is in front. One look that found nothing can be a busy app, so ask again.
                unknown = place == nil ? unknown + 1 : 0
                if let place, !place.isSamePlace(as: origin) { break }
                if unknown >= 4 { break }
                if place != nil, await vision.isCurrent(frame, origin: origin), let master = try? await vision.trackingFrame(for: frame) {
                    guard owner === tracker, !Task.isCancelled else { break }
                    moved = await owner.follow(master, on: displayId) || moved
                }
            }
            let current = await owner.currentAnchors()
            guard owner === tracker, !Task.isCancelled else { break }
            if moved || current.count != anchors.count {
                let tracked = Set(anchors.map(\.mark.id))
                let fixed = ui.overlay.marks(on: displayId).filter { !tracked.contains($0.id) }
                ui.overlay.replaceMarks(fixed + current.filter { $0.state == .active }.map(\.mark), on: displayId)
                if fixed.isEmpty, current.allSatisfy({ $0.state != .active }), current.contains(where: { $0.state == .stale }) { break }
            }
        }
        await owner.clear()
    }

    // MARK: - Interface

    private func connectUI() {
        let model = notch
        model.onSubmitPrompt = { [weak self] in self?.ask($0) }
        model.onDismissReply = { [weak self] id in
            guard let voice = self?.voice else { return }
            Task { await voice.stopSpeaking(ownedBy: id) }
        }
        model.onCancelActive = { [weak self] in self?.cancelCurrentTurn(answerOnly: true) }
        model.onStartVoice = { [weak self] in self?.startVoice(.ask) }
        model.onStartDictation = { [weak self] in self?.startVoice(.dictate) }
        model.onCopyDictation = { text in
            let board = NSPasteboard.general
            board.clearContents()
            return board.setString(text, forType: .string)
        }
        model.onStopVoice = { [weak self] in Task { await self?.releaseVoice() } }
        model.onCancelVoice = { [weak self] in
            self?.startingVoice?.cancel()
            self?.dictation = nil
            Task { await self?.voice.cancel() }
        }
        model.onConsentDecision = { [weak self] request, decision in self?.answered(request, decision) }
        model.onRemoveFile = { [weak self] id in self?.removeAttachment(id) }
        model.onAttachFile = { [weak self] url in Task { await self?.attach(url) } }
        if BuildFeatures.drive {
            model.onDriveStop = { [weak self] in self?.stopDrive() }
            model.onDrivePauseToggle = { [weak self] in self?.toggleDrivePause() }
        }
        let stealth = model.onToggleStealth
        model.onToggleStealth = { [weak self] on in
            stealth?(on)
            self?.ui.settings.model.stealthMode = on
        }
        model.$focusTick.dropFirst().sink { [weak self] _ in self?.prepareToAnswer() }.store(in: &subscriptions)
        ui.statusItem.onToggleNotch = { [weak self] in
            guard let self else { return }
            if self.live.isOpen { self.live.close() } else if self.canGoLive { self.goLive() } else { self.ui.notch.toggle() }
        }
        ui.statusItem.onDictate = { [weak self] in Task { await self?.toggleListening(.dictate) } }

        let saved = ui.settings.model
        // Published values arrive synchronously. Invalidate the old authority now,
        // independently of the debounce used for writing preferences to disk.
        func revokeOnEdit<Value: Equatable>(_ values: Published<Value>.Publisher, keepCache: @escaping (Value) -> Bool = { _ in false }) {
            values.removeDuplicates().dropFirst().sink { [weak self] value in
                guard let self else { return }
                self.stopDrive()
                // It starts afresh under the new rules, if they allow it.
                if self.live.isOpen { self.reopensLive = self.live.isMuted }
                self.live.close()
                self.live.object.close()
                if self.expectedTurnID != nil { self.cancelCurrentTurn() }
                if self.dictation != nil { self.dictation?.target = nil }
                if keepCache(value) {
                    self.stopTracking()
                    self.notch.whatRotSees = WhatRotSeesSummary()
                } else { self.clearScreen(paused: false) }
                Task { [consent = self.consent] in await consent.revokeSessionGrants() }
            }.store(in: &subscriptions)
        }
        model.$screenContext.removeDuplicates().dropFirst().sink { [weak self] mode in
            guard let self else { return }
            // Quick Actions and Settings show one choice. Saving only Off left Rot blind after every restart.
            let saved = self.ui.settings.model
            if mode != .off, self.deps.canCaptureScreen() { Task { [vision = self.vision] in await vision.warmUp() } }
            guard mode == .off || saved.defaultScreenContext != mode else { return }
            if saved.defaultScreenContext != mode { saved.defaultScreenContext = mode }
            self.deps.settings.save(saved.snapshot)
        }.store(in: &subscriptions)
        saved.$defaultScreenContext.removeDuplicates().dropFirst().sink { [weak self] mode in
            guard let self, mode == .off else { return }
            var snapshot = self.ui.settings.model.snapshot
            snapshot.screenContext = .off
            self.deps.settings.save(snapshot)
        }.store(in: &subscriptions)
        revokeOnEdit(model.$screenContext, keepCache: { $0 == .cached })
        revokeOnEdit(saved.$privacyMode)
        revokeOnEdit(saved.$driveEnabled, keepCache: { _ in true })
        revokeOnEdit(saved.$defaultScreenContext, keepCache: { $0 == .cached })
        revokeOnEdit(saved.$cliBridgeEnabled)
        revokeOnEdit(saved.$liveBrain)
        revokeOnEdit(saved.$localMLXEnabled)
        revokeOnEdit(saved.$geminiModel)
        revokeOnEdit(saved.$anthropicModel)
        revokeOnEdit(saved.$openAIModel)
        revokeOnEdit(saved.$clipboardOptIn)
        revokeOnEdit(saved.$blockedApps)
        saved.objectWillChange
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.settingsChanged() }
            .store(in: &subscriptions)
        saved.onForgetLast5Minutes = { [weak self] in Task { await self?.forgetLastFiveMinutes() } }
        saved.onExportData = { [weak self] in Task { await self?.exportMemory() } }

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.live.close()
                self.cancelCurrentTurn()
                self.clearScreen(paused: false)
            }
            .store(in: &subscriptions)
    }

    private func refreshSelection() {
        notch.selectedFiles = attachments.values.sorted { $0.path < $1.path }.map {
            AttachmentSelection(id: $0.id, name: ($0.path as NSString).lastPathComponent, revision: String($0.sha256.prefix(8)))
        }
        notch.whatRotSees.attachedFiles = notch.selectedFiles.map(\.name)
        notch.onFrameChangeRequested?()
    }

    private func consumeSelection() {
        guard selectionOwner != nil else { return }
        selectionOwner = nil
        attachments.removeAll()
        refreshSelection()
    }

    func removeAttachment(_ id: String) {
        guard attachments.removeValue(forKey: id) != nil else { return }
        selectionOwner = nil
        cancelCurrentTurn()
        refreshSelection()
        Task { await consent.revokeSessionGrants() }
    }

    func attach(_ url: URL) async {
        indexingFiles += 1
        defer { indexingFiles -= 1 }
        cancelCurrentTurn()
        do {
            try await documents.approveRoot(url)
            let added = try await documents.indexPath(url.resolvingSymlinksInPath().path)
            for document in added { attachments[document.id] = document }
            refreshSelection()
        } catch {
            notch.activeError = (error as? AppError) ?? AppError(code: .invalidInput, userMessage: "That file couldn't be read.")
            notch.transition(to: .error)
        }
    }

    func forgetLastFiveMinutes() async {
        guard !forgetting else { return }
        let generation = memory.database.invalidateMemoryWrites()
        forgetting = true
        defer { forgetting = false }
        startingVoice?.cancel()
        dictation = nil
        if notch.dictationReview != nil { notch.collapse() }
        let since = Date().addingTimeInterval(-300)
        live.close()
        live.object.close()
        cancelCurrentTurn()
        savingAnswer?.cancel()
        clearScreen(paused: false)
        ui.overlay.hideAll()
        await consent.revokeSessionGrants()
        await research.clearCache()
        await documents.clearTokenCache()
        await clearingScreen?.value
        do {
            try await memory.forgetSince(since, generation: generation)
            ui.settings.model.problems[.memory] = nil
        } catch {
            logger.error("memory.forget_failed", detail: String(describing: type(of: error)))
            ui.settings.model.problems[.memory] = "The last 5 minutes could not be deleted."
            return
        }
        notch.followUps = []
        notch.activeError = nil
        notch.messages.removeAll { $0.createdAt >= since }
        notch.streamingText = ""
    }

    private func exportMemory() async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "rot-memory.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try await memory.exportAllJSON(to: url) }
        catch {
            notch.activeError = AppError(code: .storageFailed, userMessage: "Memory export was interrupted. The previous file is unchanged.")
            notch.transition(to: .error)
        }
    }

    private func answered(_ request: ConsentRequest, _ decision: ConsentDecision) {
        if let offer = offeredDrive, offer.requestId == request.id {
            offeredDrive = nil
            if decision == .deny {
                notch.collapse()
            } else {
                startDrive(offer.goal)
            }
            return
        }
        if let activeDrive {
            // The pointer is wherever the user left it after answering. Measure takeovers from there.
            Task {
                await interceptor.setDrivePointerOrigin(CGEvent(source: nil)?.location)
                activeDrive.bridge.setConfirming(false)
                await consent.answer(id: request.id, decision)
            }
            if decision != .deny { notch.transition(to: .drive) }
            return
        }
        Task { await consent.answer(id: request.id, decision) }
    }

    // MARK: - Drive

    func startDrive(_ goal: String) {
        guard BuildFeatures.drive else {
            driveProblem(BuildFeatures.driveUnavailable.userMessage)
            return
        }
        guard settings.driveEnabled, driveTask == nil else { return }
        guard notch.screenContext != .off else {
            driveProblem("Rot needs to see the screen to work in your apps. Set Screen to Current first.")
            return
        }
        driveTask = Task {
            await runDrive(goal)
            driveTask = nil
            activeDrive = nil
        }
    }

    /// Why Rot may not use the mouse and keyboard now. Nil when it may.
    private func driveRefusal() async -> String? {
        guard BuildFeatures.drive, deps.drive != nil else { return BuildFeatures.driveUnavailable.userMessage }
        guard settings.driveEnabled else { return "Working in your apps is off. Turn on Drive in Settings." }
        guard rulesReady, deps.canControlMac(), deps.canCaptureScreen() else {
            return "Drive needs Accessibility and Screen Recording. Turn them on in Settings → Diagnostics & Permissions."
        }
        // Without the tap nobody could take the mouse back, so Drive must not move it.
        if !inputTapRunning, !(await startInputTapIfAllowed()) {
            return "Drive can't start because Rot can't see Escape or your mouse. Turn on Input Monitoring in Settings."
        }
        return nil
    }

    private func makeDriveRun(
        planner: any DrivePlanning, reporter: DriveReporter, config: DriveConfiguration, refuse: @escaping @MainActor @Sendable () -> Void
    ) -> DriveRun {
        let hardware = deps.drive ?? DriveHardware(), sink = hardware.makeSink(), ui = ui
        let handback = HandbackController(
            sessionTag: sink.sessionTag,
            interceptor: interceptor.scoped("drive"),
            mouseNudgeThresholdPt: settings.mouseNudgePoints
        )
        let bridge = HandbackBridge(handback: handback) { Task { @MainActor in refuse() } }
        bridge.setOwnPanels(ownPanelsCG())
        let coordinator = DriveCoordinator(
            planner: planner,
            vision: ApprovedVision(vision: vision, approvedOrigin: { [assembler] in await assembler.approvedOrigin() }),
            eventSink: sink,
            appLayer: hardware.appLayer,
            axLayer: hardware.axLayer,
            handback: handback,
            eventBus: bus,
            uiReporter: reporter,
            riskGate: DriveRiskGate(basePolicy: RiskPolicy(
                blockedBundleIDs: RiskPolicy.defaultBlockedBundleIDs.union(ScreenSource.lookOnlyBundles).union(settings.blockedApps)
            )),
            excludedRectsProvider: { display in await ui.ownPanels(on: display) },
            config: config
        )
        return DriveRun(coordinator: coordinator, bridge: bridge, interceptor: interceptor,
                        sinkTag: sink.sessionTag, nudge: settings.mouseNudgePoints)
    }

    private func runDrive(_ goal: String) async {
        if let refusal = await driveRefusal() {
            driveProblem(refusal)
            return
        }
        await voice.stopSpeaking()
        let ui = ui, broker = consent
        let reporter = DriveReporter(
            interceptor: interceptor,
            onState: { [weak self] state, detail in self?.driveState(state, detail) },
            onPreview: { [weak self] proposal, rect in
                guard let self else { return }
                self.notch.driveHUD.currentActionLabel = proposal.intent
                self.notch.driveHUD.targetRect = rect
                ui.overlay.updateDriveHUD(self.notch.driveHUD, showsPanel: false)
            },
            onEntry: { [weak self] entry in self?.notch.driveHUD.stepIndex = entry.stepIndex + 1 }
        )
        let config = DriveConfiguration(
            maxActiveDurationSeconds: 300,
            mouseNudgeThresholdPt: settings.mouseNudgePoints,
            allowCloud: settings.privacyMode != .localOnly,
            privacyMode: settings.privacyMode,
            enableBrowserLayer: false,
            sessionId: "drive",
            settleMs: 450
        )
        let run = makeDriveRun(planner: BrainDrivePlanner(brain: brain, privacyMode: settings.privacyMode),
                               reporter: reporter, config: config) { [weak self] in self?.refuseOpenStep() }
        activeDrive = run
        notch.driveHUD = DriveHUDState(isActive: true, totalSteps: config.maxSteps, currentActionLabel: goal)
        notch.transition(to: .drive)
        ui.statusItem.update(status: .drive, privacyMode: settings.privacyMode)
        run.bridge.setOwnPanels(ownPanelsCG())

        do {
            finishDrive(try await run.execute(goal) { await broker.decision(for: $0) })
        } catch {
            finishDrive(nil)
            driveProblem((error as? AppError)?.userMessage ?? "Drive stopped because something went wrong.")
        }
    }

    private func driveState(_ state: JobState, _ detail: String) {
        guard notch.driveHUD.isActive else { return }
        notch.driveHUD.isPaused = state == .pausedUser
        if !detail.isEmpty { notch.driveHUD.currentActionLabel = detail }
        if state == .pausedUser, notch.mode != .drive { notch.transition(to: .drive) }
    }

    private func finishDrive(_ summary: DriveRunSummary?) {
        notch.driveHUD = DriveHUDState()
        ui.overlay.updateDriveHUD(notch.driveHUD, showsPanel: false)
        ui.statusItem.update(status: .idle, privacyMode: settings.privacyMode)
        guard let summary else { return }
        switch summary.state {
        case .failed:
            break // The coordinator already published the reason.
        case .cancelled:
            if notch.mode == .drive || notch.mode == .consent || notch.mode == .thinking { notch.collapse() }
        default:
            notch.isTurnActive = false
            notch.streamingText = summary.message
            notch.messages.append(ChatMessageItem(role: .assistant, text: summary.message))
            notch.transition(to: .streaming)
        }
    }

    private func driveProblem(_ message: String) {
        notch.activeError = AppError(code: .driveBlocked, userMessage: message)
        notch.transition(to: .error)
    }

    private func stopDrive() {
        guard let coordinator = activeDrive?.coordinator else { return }
        Task { await coordinator.stop() }
        refuseOpenStep()
    }

    private func refuseOpenStep() {
        guard activeDrive != nil, notch.activeConsent?.kind == .driveAction else { return }
        notch.resolveConsent(.deny)
    }

    private func toggleDrivePause() {
        guard let coordinator = activeDrive?.coordinator else { return }
        let resuming = notch.driveHUD.isPaused
        notch.driveHUD.isPaused = !resuming
        Task {
            if resuming {
                await interceptor.setDrivePointerOrigin(CGEvent(source: nil)?.location)
                await coordinator.resume()
            } else {
                await coordinator.pause(reason: "Paused")
            }
        }
    }

    private func ownPanelsCG() -> [CGRect] {
        let height = CGDisplayBounds(CGMainDisplayID()).height
        return ui.overlay.exclusionRects.map { CoordinateMapper.appKitRectToCG($0, primaryHeight: height) }
    }

    // MARK: - Live

    /// The live session sends a picture with everything the user says, so it needs the setting that allows that.
    var canGoLive: Bool {
        storageReady && rulesReady && !forgetting && settings.privacyMode == .cloudFast && brainIsReady
    }

    private var brainChoice: LiveBrain { settings.liveBrain ?? .claude }

    /// The chosen model is on this Mac, or has its key.
    private var brainIsReady: Bool {
        switch brainChoice {
        case .claude: settings.cliBridgeEnabled && deps.liveModel != nil
        case .codex: settings.cliBridgeEnabled && deps.installedCLIs().contains(LiveBrain.codex.connection!)
        case .gemini: ui.settings.model.hasKey(for: .gemini)
        }
    }

    private var otherBrain: LiveConnection? { deps.otherBrain(brainChoice, deps.secretStore, settings.geminiModel) }
    func makeLiveModel() -> (any LiveModelStreaming)? { brainChoice == .claude ? deps.liveModel?() : otherBrain?.model() }
    func makeModelBuilder() -> (any ModelBuilding)? { brainChoice == .claude ? deps.modelBuilder?() : otherBrain?.builder() }

    /// Falls back to the panel when a live session is not possible.
    private func goLive(typing: Bool = false) {
        guard canGoLive else {
            if typing { ui.notch.show() } else { Task { await toggleListening(.ask) } }
            return
        }
        cancelCurrentTurn()
        stopDrive()
        notch.collapse()
        live.open(typing: typing)
    }

    func makeLiveRun(_ planner: LivePlanner) -> DriveRun {
        let id = planner.turn, panel = live.panel
        let reporter = DriveReporter(
            interceptor: interceptor,
            onState: { [weak self] state, detail in self?.live.driveState(state, detail, turn: id) },
            onGlide: { panel.moveAgentCursor(to: $0, on: $1, duration: $2) },
            onPress: { panel.agentCursorPressed() }
        )
        var config = DriveConfiguration(
            maxActiveDurationSeconds: 600,
            mouseNudgeThresholdPt: settings.mouseNudgePoints,
            previewDurationMs: 0,
            allowCloud: true,
            privacyMode: settings.privacyMode,
            enableBrowserLayer: false,
            sessionId: "live",
            settleMs: 600
        )
        config.autoResumeSeconds = 1.2
        config.continuesAfterRefusal = true
        config.adaptiveSettle = true
        config.concurrentObservation = true
        config.lightweightObservation = true
        config.scaleGlideByDistance = true
        config.axBudgetMs = 250
        config.followsOwnSteps = true
        return makeDriveRun(planner: planner, reporter: reporter, config: config) { [weak self] in self?.live.refuseOpenStep() }
    }

    func liveDriveRefusal() async -> AppError? {
        await driveRefusal().map { AppError(code: .driveBlocked, userMessage: $0) }
    }

    private var livePanels = 0

    /// Rot must neither click its own panels nor take the user's clicks on them for an interruption.
    func livePanelsMoved(_ rects: [CGRect]) {
        for (index, rect) in rects.enumerated() { ui.overlay.setExclusionRect(rect, for: "live\(index)") }
        for index in rects.count..<max(rects.count, livePanels) { ui.overlay.setExclusionRect(nil, for: "live\(index)") }
        livePanels = rects.count
        live.panelsMoved(to: ownPanelsCG())
    }

    func liveObjectMoved(_ rect: CGRect?) {
        ui.overlay.setExclusionRect(rect, for: "object")
        live.panelsMoved(to: ownPanelsCG())
    }

    func setLiveModal(_ state: InterceptorModalState) {
        Task { await interceptor.setModalState(state, owner: "live") }
    }

    /// Draws a mark and keeps it attached to the window it was drawn on.
    func showLiveMark(_ mark: DrawMark, from look: DriveObservation) {
        ui.overlay.addMark(mark)
        guard let envelope = look.frameEnvelope, let jpeg = look.jpegData else { return }
        let owner = tracker
        Task {
            guard let origin = await assembler.approvedOrigin(), origin.bundleId == envelope.bundleId else { return }
            await refiner.remember(.init(frame: CapturedFrame(envelope: envelope, jpegData: jpeg), candidates: []), for: mark.turnId)
            await follow(mark, owner: owner, origin: origin)
        }
    }

    // MARK: - Settings

    private func settingsChanged() {
        guard storageReady else { return }
        let next = ui.settings.model.snapshot
        guard next != settings else { return }
        let previous = settings
        settings = next
        if previous.screenContext != next.screenContext { notch.screenContext = next.screenContext }
        deps.settings.save(next)
        let earlier = applyingSettings
        applyingSettings = Task {
            await earlier?.value
            await applySettings(previous: previous)
        }
    }

    private func applySettings(previous: SettingsSnapshot?) async {
        let s = settings
        notch.privacyMode = s.privacyMode
        notch.stealthMode = s.stealthMode
        notch.displayStyle = ui.settings.model.displayStyle
        notch.appearance = ui.settings.model.appearance
        ui.notch.panel.sharingType = s.stealthMode ? .none : .readOnly
        live.panel.sharingType = s.stealthMode ? .none : .readOnly
        live.object.stage.sharingType = s.stealthMode ? .none : .readOnly
        ui.statusItem.update(status: ui.statusItem.currentStatus, privacyMode: s.privacyMode)
        if previous == nil, notch.screenContext != s.screenContext {
            notch.screenContext = s.screenContext
        }

        if let previous, previous.privacyMode != s.privacyMode { await consent.revokeSessionGrants() }
        await brain.updateConfigurations(ProviderPlan.configurations(for: s, hasLocalModel: deps.localModel != nil || deps.brainClients?[.localMLX] != nil))
        await interceptor.setProfile(ui.settings.model.hotkeyPreset.profile)
        await voice.configure(speed: s.speechSpeed)
        live.voice.speed = s.speechSpeed
        live.voice.isOn = s.speakReplies ?? true
        if !live.voice.isOn { live.voice.stop() }
        (deps.tts as? NaturalTTSEngine)?.voiceName = s.voiceName ?? "F1"
        await assembler.setClipboardOptIn(s.clipboardOptIn)
        do {
            try await syncBlocklist(s.blockedApps)
            ui.settings.model.problems[.screenPrivacy] = nil
            rulesReady = true
        } catch {
            rulesReady = false
            clearScreen(paused: true)
            ui.settings.model.problems[.screenPrivacy] = "Screen paused because privacy rules could not be applied."
        }
        if !s.localMLXEnabled, previous?.localMLXEnabled == true { await sidecar?.stop() }
        if let previous, previous.launchAtLogin != s.launchAtLogin, !RotWindowPolicy.isHeadless {
            ui.settings.model.problems[.general] = LoginItem.set(s.launchAtLogin)
        }
        if let muted = reopensLive, settings == s {
            reopensLive = nil
            if canGoLive, !live.isOpen { live.open(muted: muted) }
        }
    }

    private func syncBlocklist(_ apps: [String]) async throws {
        let wanted = Set(apps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let entries = try await memory.listBlocklist()
        var known = Set<String>()
        for entry in entries {
            guard let bundle = entry.bundleId?.lowercased(), entry.reason == "Added in Settings" else { continue }
            known.insert(bundle)
            // Built-in entries stay on: the list in Settings can only add to them.
            let on = wanted.contains(bundle) || entry.id.hasPrefix("default-app-")
            if entry.enabled != on { try await memory.setBlocklistEntryEnabled(id: entry.id, enabled: on) }
        }
        for bundle in wanted.subtracting(known) {
            _ = try await memory.addBlocklistEntry(bundleId: bundle, reason: "Added in Settings")
        }
    }
}

/// Lets closures created before the runtime exists reach it later.
private final class LateWiring: @unchecked Sendable {
    private let lock = NSLock()
    private weak var storedRuntime: RotRuntime?
    private weak var storedBrain: BrainService?

    var runtime: RotRuntime? {
        get { lock.withLock { storedRuntime } }
        set { lock.withLock { storedRuntime = newValue } }
    }

    var brain: BrainService? {
        get { lock.withLock { storedBrain } }
        set { lock.withLock { storedBrain = newValue } }
    }
}

extension RotUICoordinator {
    /// Rot's visible panels on one display, as Drive sees coordinates.
    func ownPanels(on displayId: CGDirectDisplayID) -> [NormalizedRect] {
        guard let screen = NSScreen.screens.first(where: {
            $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == displayId
        }) else { return [] }
        return overlay.exclusionRects.compactMap {
            CoordinateMapper.appKitRectToNormalized($0, displayFrameAppKit: screen.frame)
        }
    }
}
