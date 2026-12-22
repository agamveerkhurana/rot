import AppKit
import RotBrain
import RotCore
import RotDrive
import RotPlatform
import RotUI
import RotVision
import RotVoice
import Foundation

/// One continuous session: it listens, looks, answers on screen and works in the user's apps, and can be redirected at any moment.
/// The model only proposes. `DriveCoordinator` still checks every mouse and keyboard step before it happens.
@MainActor
final class LiveController {
    let view = LiveViewModel()
    let panel: LivePanelController
    let object: LiveObject
    let voice: LiveVoice
    private unowned let runtime: RotRuntime
    private let logger = DiagnosticLogger(category: "live")

    private(set) var isOpen = false
    private var muted = false
    private var model: (any LiveModelStreaming)?
    private var listener: LiveListener?
    private var listening: Task<Void, Never>?
    private var idle: Task<Void, Never>?

    // The request under way
    private var work: Task<Void, Never>?
    private var stopping: Task<Void, Never>?
    private var turn = TurnID.new()
    private var said: [String] = []
    private var unanswered: [String] = []
    private var drive: DriveRun?
    private var isControlling = false
    private var reopensTyping = false
    private var reply: LiveReply?
    /// What the current reply was written about. Its coordinates and refs mean nothing on any other look.
    private var seen: DriveObservation?
    private var firstStep: DriveActionProposal?
    private var reported = 0

    /// Whatever is said near an open microphone is sent with a picture of the screen, so an unattended session stops listening.
    static let idleLimit = Duration.seconds(300)

    init(runtime: RotRuntime) {
        self.runtime = runtime
        panel = LivePanelController(model: view)
        object = LiveObject { [weak runtime] in runtime?.makeModelBuilder() }
        voice = LiveVoice(engine: runtime.deps.tts)
        // Panels still settle for a moment after everything else is gone.
        panel.onExclusionRectsChanged = { [weak runtime] in runtime?.livePanelsMoved($0) }
        object.stage.onExclusionRectChanged = { [weak runtime] in runtime?.liveObjectMoved($0) }
        object.onProblem = { [weak self] in
            guard let self, self.isOpen else { return }
            self.answer($0, LiveTextStyle())
        }
        object.stage.onStep = { [voice] step in
            voice.stop()
            // The card shows these words already.
            voice.say("\(step.title). \(step.text)")
        }
        voice.onCaption = { [view] in view.caption = $0 }
        voice.onChange = { [weak self] in
            guard let self else { return }
            if self.work == nil { self.settle() }
            self.updateHearing()
        }
        view.onStop = { [weak self] in self?.stopPressed() }
        view.onSubmit = { [weak self] in self?.heard($0) }
        view.onToggleMute = { [weak self] in
            guard let self else { return }
            Task { await self.setMuted(!self.muted) }
        }
        view.onConsent = { [consent = runtime.consent] request, decision in
            Task { await consent.answer(id: request.id, decision) }
        }
        view.onOpenSettings = { [weak runtime] in runtime?.ui.settings.showSettings() }
    }

    // MARK: - Session

    var isMuted: Bool { muted }

    func open(typing: Bool = false, muted quiet: Bool = false) {
        if !isOpen {
            guard let model = runtime.makeLiveModel() else { return }
            isOpen = true
            muted = typing || quiet
            self.model = model
            view.error = nil
            view.reply = ""
            view.partial = ""
            settle()
            panel.show(on: nil)
            Task { await model.warmUp() }
            voice.warmUp()
            if !muted { startListening() }
            restartIdleTimer()
            logger.info("live.opened")
        }
        if typing { view.isTyping = true }
    }

    func close() {
        guard isOpen else { return }
        stopWork()
        voice.stop()
        object.stopBuilding()
        isOpen = false
        idle?.cancel()
        listening?.cancel()
        let listener = listener, model = model
        self.listener = nil
        self.model = nil
        stopping = Task { [stopping] in
            await stopping?.value
            await listener?.stop()
            await model?.end()
        }
        view.isTyping = false
        runtime.stopTracking()
        panel.clearNotes()
        panel.hide()
        logger.info("live.closed")
    }

    func finishClosing() async {
        await stopping?.value
        await object.finishClosing()
    }

    func toggle() { isOpen ? close() : open() }

    /// The voice shortcut: open, interrupt, listen again, or close, whichever is next.
    func shortcut() {
        if isBusy { interrupt() } else if muted { Task { await setMuted(false) } } else { close() }
    }

    /// Stops the talking and the work and listens. A 3D object being built carries on.
    func interrupt() {
        guard isBusy else { return }
        voice.stop()
        stopWork()
        Task { await setMuted(false) }
    }

    private var isBusy: Bool { work != nil || voice.isSpeaking }
    private var ignoring = false
    private var hearingAgain: Task<Void, Never>?

    /// What people in the room say, and Rot's own voice, must not interrupt it unless the user wants that.
    /// A card waiting for an answer may still be refused by voice.
    func updateHearing() {
        hearingAgain?.cancel()
        let ignore = !(runtime.settings.voiceInterrupts ?? false) && (voice.isSpeaking || work != nil && view.consent == nil)
        if ignore {
            ignoring = true
            view.partial = ""
            Task { [listener] in await listener?.setIgnoring(true) }
        } else if ignoring {
            hearingAgain = Task { [weak self] in
                // The room still rings with the last word.
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, !Task.isCancelled else { return }
                self.ignoring = false
                await self.listener?.setIgnoring(false)
            }
        }
    }

    private func answer(_ text: String, _ style: LiveTextStyle) {
        voice.say(text) { [view] in
            view.replyStyle = style
            view.reply = text
        }
    }

    private func stopPressed() { if !stopEverything() { close() } }

    /// Escape stops the work. Pressed twice it ends the session.
    func escape() { _ = stopEverything() }

    private func stopEverything() -> Bool {
        guard work != nil || object.isBuilding || voice.isSpeaking else { return false }
        voice.stop()
        stopWork()
        object.stopBuilding()
        return true
    }

    func setMuted(_ on: Bool) async {
        guard isOpen, muted != on else { return }
        muted = on
        view.partial = ""
        view.error = nil
        if work == nil { settle() }
        restartIdleTimer()
        if let listener { await listener.setMuted(on) } else if !on { startListening() }
    }

    /// Push-to-talk released: act on what was said without waiting for a pause.
    func flush() { Task { await listener?.flush() } }

    private func startListening() {
        listening?.cancel()
        let listener = LiveListener(audio: runtime.deps.audio, stt: runtime.deps.stt)
        self.listener = listener
        listening = Task { [weak self] in
            do {
                for await event in try await listener.start() {
                    guard let self, !Task.isCancelled else { return }
                    self.handle(event)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.microphoneFailed((error as? AppError)?.userMessage ?? "The microphone didn't start.")
            }
        }
    }

    private func microphoneFailed(_ message: String) {
        logger.warning("live.microphone_failed")
        listener = nil
        muted = true
        if work == nil { settle() }
        view.error = AppError(code: .voiceFailed, userMessage: message, suggestedAction: "You can type instead.")
    }

    func handle(_ event: LiveSpeechEvent) {
        guard !muted else { return }
        if ignoring { if case .failed(let message) = event { microphoneFailed(message) }; return }
        switch event {
        case .level(let level): view.level = Double(level)
        case .partial(let words):
            let words = voice.userWords(words, isFinal: false)
            view.partial = words
            if voice.isSpeaking, OwnVoiceFilter.interrupts(words) { voice.stop() }
        case .utterance(let words):
            view.partial = ""
            let words = voice.userWords(words, isFinal: true)
            if view.consent != nil, !(runtime.settings.voiceInterrupts ?? false), !LivePrompt.isNo(words) { return }
            heard(words)
        case .failed(let message): microphoneFailed(message)
        }
    }

    private func restartIdleTimer() {
        idle?.cancel()
        guard isOpen, !muted else { return }
        idle = Task { [weak self] in
            try? await Task.sleep(for: Self.idleLimit)
            guard let self, !Task.isCancelled else { return }
            guard self.work == nil else { return self.restartIdleTimer() }
            await self.setMuted(true)
            self.view.reply = "I stopped listening. Click me to go on."
        }
    }

    // MARK: - Requests

    func heard(_ words: String) {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOpen, !words.isEmpty else { return }
        restartIdleTimer()
        view.error = nil
        let wasSpeaking = voice.isSpeaking
        voice.stop()
        if let request = view.consent {
            // Saying no is enough to refuse. Approving takes a click, because anyone in the room can say yes.
            if LivePrompt.isNo(words) {
                Task { [consent = runtime.consent] in await consent.answer(id: request.id, .deny) }
                return
            }
            // Anything else changes the request, so what was waiting for approval is no longer it.
            stopWork()
        } else if LivePrompt.isStop(words) {
            if !wasSpeaking || work != nil { _ = stopEverything() }
            return
        } else if work == nil, object.answers(words) {
            return
        }
        said.append(words)
        unanswered.append(words)
        if isControlling { yieldKeyboard() }
        guard work == nil else {
            // The reply under way was written without knowing this. The next one takes it into account.
            reply?.discard()
            if isControlling, let drive { Task { await drive.coordinator.amend(goal: words) } }
            return
        }
        start()
    }

    private func start() {
        let id = TurnID.new()
        turn = id
        isControlling = false
        view.phase = .thinking
        defer { updateHearing() }
        // A request can still be winding down when the app lets go of everything.
        work = Task { [weak self, runtime, stopping] in
            defer { withExtendedLifetime(runtime) {} }
            await stopping?.value
            await self?.respond(id)
            guard let self, self.turn == id else { return }
            self.said = self.unanswered
            // Said in the moment between the last command and here.
            if self.unanswered.isEmpty { self.work = nil; self.settle() } else { self.start() }
        }
    }

    func stopWork() {
        guard work != nil else { return }
        turn = TurnID.new()
        work?.cancel()
        work = nil
        said = []
        unanswered = []
        firstStep = nil
        reply?.discard()
        reply = nil
        view.consent = nil
        let drive = drive, model = model
        self.drive = nil
        stopping = Task { [stopping, consent = runtime.consent] in
            await stopping?.value
            await drive?.coordinator.stop()
            await consent.revokeSessionGrants()
            await model?.interrupt()
        }
        settle()
    }

    /// Rot's typing would land in its own text field while that has the keyboard.
    private func yieldKeyboard() {
        guard view.isTyping else { return }
        reopensTyping = true
        view.isTyping = false
    }

    /// How it looks when nothing is under way.
    private func settle() {
        isControlling = false
        if reopensTyping, isOpen, work == nil { view.isTyping = true }
        reopensTyping = false
        view.phase = voice.isSpeaking ? .speaking : muted ? .muted : .listening
        updateHearing()
        panel.hideAgentCursor()
        // Escape must reach Rot while it talks.
        runtime.setLiveModal(voice.isSpeaking ? .thinkingOrSpeaking : .none)
    }

    private func respond(_ id: TurnID) async {
        let began = ContinuousClock.now
        func elapsed() -> Int { Int(began.duration(to: .now) / .milliseconds(1)) }
        runtime.stopTracking()
        runtime.setLiveModal(.thinkingOrSpeaking)
        let drive = runtime.makeLiveRun(LivePlanner(live: self, turn: id))
        self.drive = drive
        reply = nil
        seen = nil
        reported = 0
        do {
            var look: DriveObservation?, problem: String?
            if runtime.settings.screenContext == .off {
                problem = "The Screen setting is Off."
            } else {
                // A window that was opening or changing just then is usually ready a moment later.
                for attempt in 0..<4 where look == nil && turn == id {
                    if attempt > 0 { try? await Task.sleep(for: .milliseconds(200)) }
                    do { look = try await drive.coordinator.look() } catch {
                        problem = (error as? AppError)?.userMessage ?? "The screen could not be read."
                        logger.warning("live.look_failed", detail: problem ?? "")
                        if (error as? AppError)?.retryable != true { break }
                    }
                }
                if look != nil { problem = nil }
            }
            guard turn == id else { return }
            logger.info("live.looked", detail: "ms=\(elapsed())")
            guard let step = try await nextStep(on: look, history: [], problem: problem), turn == id else { return }
            logger.info("live.first_step", detail: "ms=\(elapsed()) kind=\(step.action.kind.rawValue)")
            guard step.action.kind != .done else { return }
            if let refusal = await runtime.liveDriveRefusal() {
                reply?.discard()
                await model?.interrupt()
                if turn == id { view.error = refusal }
                return
            }
            guard turn == id else { return }
            firstStep = step
            isControlling = true
            yieldKeyboard()
            view.phase = .working
            let summary = try await drive.execute(said.joined(separator: "\n"), startingFrom: look) { [weak self] in
                await self?.ask($0, turn: id) ?? .deny
            }
            guard turn == id else { return }
            logger.info("live.finished", detail: "ms=\(elapsed()) steps=\(summary.stepsExecuted) state=\(summary.state.rawValue)")
            if summary.state == .failed || summary.state == .pausedUser {
                view.error = AppError(code: .driveBlocked, userMessage: summary.message)
            }
        } catch {
            guard turn == id, !(error is CancellationError) else { return }
            let error = (error as? AppError) ?? AppError(code: .internalError, userMessage: "That didn't work. Try again.")
            logger.warning("live.failed", detail: "\(error.code.rawValue) \(error.technicalDetail ?? "")")
            view.error = error
        }
    }

    private func ask(_ request: ConsentRequest, turn id: TurnID) async -> ConsentDecision {
        guard turn == id else { return .deny }
        view.phase = .confirming
        view.consent = request
        voice.say("Have a look at this, and click to allow it.")
        updateHearing()
        logger.info("live.approval_asked")
        let answer = await runtime.consent.decision(for: request)
        logger.info("live.approval_answered", detail: answer.rawValue)
        if view.consent?.id == request.id { view.consent = nil }
        if turn == id { view.phase = .working }
        updateHearing()
        return answer
    }

    /// Escape or the emergency keys while a step waits for approval.
    func refuseOpenStep() {
        guard let request = view.consent else { return }
        Task { [consent = runtime.consent] in await consent.answer(id: request.id, .deny) }
    }

    // MARK: - The conversation with the model

    /// Shows everything in the reply that is only for the user's eyes, and returns the first thing to do. Nil when finished.
    private func nextStep(on look: DriveObservation?, history: [DriveTimelineEntry], problem: String? = nil) async throws -> DriveActionProposal? {
        let id = turn
        var missed = false
        for _ in 0..<12 {
            if !unanswered.isEmpty {
                reply?.discard()
                reply = nil
            }
            let reply: LiveReply
            if let open = self.reply { reply = open } else {
                // The coordinator skipped the picture because no reply was due. Now one is.
                if let look, look.jpegData == nil, isControlling { return Self.lookAgain }
                guard let model else { throw CancellationError() }
                var results = Array(history.dropFirst(reported)).filter { $0.kind != .wait || $0.status != .ok }
                if missed { results.append(Self.missedStep) }
                missed = false
                let text = LivePrompt.turn(said: unanswered, look: look, results: results, problem: problem, object: object.summary, grid: model.usesGrid)
                unanswered = []
                reported = history.count
                seen = look
                if view.phase == .listening { view.phase = .thinking }
                let stream = await model.send(LiveModelTurn(text: text, jpeg: look?.jpegData))
                guard turn == id else { throw CancellationError() }
                reply = LiveReply(stream)
                self.reply = reply
                if !unanswered.isEmpty { reply.discard() }
            }
            var done = false, ignored = false
            while !missed, !done, let command = try await reply.next() {
                guard turn == id else { throw CancellationError() }
                switch command {
                case .step(let arguments):
                    if let step = try proposal(from: arguments, now: look) { return step }
                    // It named something that is gone, and the rest of the reply counted on it.
                    reply.discard()
                    missed = true
                case .done: done = true
                case .ignore: ignored = true
                default: show(command)
                }
            }
            guard turn == id else { throw CancellationError() }
            self.reply = nil
            if !unanswered.isEmpty || missed { continue }
            // Someone talking in the room must not end the work under way.
            if ignored, isControlling { continue }
            // Steps without "done" mean it wants to see what they did.
            if done || !reply.hadStep { return nil }
        }
        return nil
    }

    private static let missedStep = DriveTimelineEntry(
        stepIndex: 0, layer: .ax, kind: .axPress, intent: "The control you named", riskTier: .t1Reversible,
        status: .error, verified: false, message: "It is not on this screen. Choose from the current list.")

    private static let lookAgain = DriveActionProposal(
        action: DriveAction(kind: .wait, declaredRisk: .t0Read), intent: "Look again", durationMs: 1)

    private func proposal(from arguments: [String: JSONValue], now look: DriveObservation?) throws -> DriveActionProposal? {
        guard let seen, let look else {
            throw AppError(code: .captureFailed, userMessage: "I can't work in your apps while I can't see the screen.")
        }
        var arguments = arguments
        if arguments["action"]?.stringValue == "give_up" {
            show(.say(arguments["intent"]?.stringValue ?? "I can't do that.", .init()))
            arguments["action"] = .string("done")
        }
        if look.observationId != seen.observationId {
            if arguments["coord"] != nil, look.frontmostBundleId != seen.frontmostBundleId { return nil }
            if let ref = arguments["ref"]?.stringValue {
                guard let now = LivePrompt.same(ref, from: seen, in: look) else { return nil }
                arguments["ref"] = .string(now)
            }
        }
        return try BrainDrivePlanner.proposal(from: arguments, format: format, imageSize: imageSize, displayId: look.displayId)
    }

    private var format: CoordFormat { model?.usesGrid == true ? .xy1000 : .xyPx }
    private var imageSize: PixelSize? { seen?.jpegData.flatMap(BrainService.pixelSize) }

    private func point(_ pair: [Double]?) -> NormalizedPoint? {
        pair.flatMap { CoordinateNormalizer.normalizePoint($0, format: format, imageSize: imageSize) }
    }

    private func show(_ command: LiveCommand) {
        switch command {
        case .say(let text, let style):
            answer(text, style)
        case .speech(let speech):
            voice.play(speech) { [view] in
                view.replyStyle = LiveTextStyle()
                view.reply = $0
            }
        case .note(let text, let at):
            panel.addNote(id: UUID().uuidString, text: text, at: point(at), displayId: seen?.displayId ?? CGMainDisplayID())
        case .mark(let kind, let at, let rect, let to, let points, let label):
            guard let seen else { return }
            var box: NormalizedRect?
            if let rect, rect.count == 4, let a = point([rect[0], rect[1]]), let b = point([rect[2], rect[3]]) {
                box = .clamped(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            }
            let path = points?.compactMap(point)
            guard var anchor = point(at) ?? box?.center ?? path?.first else { return }
            if box == nil, path == nil, let control = LivePrompt.control(at: anchor, in: seen) {
                box = control
                anchor = control.center
            }
            runtime.showLiveMark(DrawMark(turnId: turn, displayId: seen.displayId, kind: kind, anchor: anchor,
                                          end: point(to), rect: box, points: path, label: label), from: seen)
        case .clear:
            runtime.stopTracking()
            panel.clearNotes()
        case .model3D(let prompt):
            object.build(prompt, jpeg: LiveObject.needsScreen(said) ? seen?.jpegData : nil)
        case .modelView(let view): object.show(view)
        case .step, .done, .ignore: break
        }
    }

    var needsPicture: Bool { reply?.finishesWithoutLooking != true }

    func plan(on look: DriveObservation, history: [DriveTimelineEntry], for id: TurnID) async throws -> DriveActionProposal {
        // The user is typing to Rot. Nothing happens until they are done.
        while turn == id, view.isTyping { try await Task.sleep(for: .milliseconds(100)) }
        guard turn == id else { throw CancellationError() }
        if let step = firstStep {
            firstStep = nil
            if unanswered.isEmpty { return step }
        }
        if let last = history.last, last.status != .ok, history.count > reported {
            // The rest of the reply assumed that this step worked.
            reply?.discard()
            reply = nil
        }
        return try await nextStep(on: look, history: history)
            ?? DriveActionProposal(action: DriveAction(kind: .done, displayId: look.displayId, declaredRisk: .t0Read),
                                   intent: view.reply.isEmpty ? "Done" : view.reply)
    }

    // MARK: - Progress from Drive

    func panelsMoved(to rects: [CGRect]) { drive?.bridge.setOwnPanels(rects) }

    func driveState(_ state: JobState, _ detail: String, turn id: TurnID) {
        guard turn == id, isControlling else { return }
        switch state {
        case .cancelled: stopWork()
        case .pausedUser:
            // Escape means stop. Moving the mouse only means "wait".
            if detail.contains("Escape") { stopWork() } else { view.phase = .paused }
        case .running: view.phase = .working
        default: break
        }
    }
}

/// Asks the live conversation for the next step of one request. A run that was replaced gets no more steps.
struct LivePlanner: DrivePlanning {
    let live: LiveController
    let turn: TurnID

    var needsPicture: Bool { get async { await live.needsPicture } }

    func nextStep(goal: String, observation: DriveObservation, history: [DriveTimelineEntry], remainingSteps: Int) async throws -> DriveActionProposal {
        try await live.plan(on: observation, history: history, for: turn)
    }
}
