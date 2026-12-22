#if DEBUG
import AppKit
import AVFoundation
import Carbon.HIToolbox
import RotBrain
import RotContext
import RotCore
import RotPlatform
@testable import RotRuntime
import RotUI
import RotVision
import RotVoice
import CoreGraphics
import Foundation
import SwiftUI

/// Runs the built app without showing a window, touching saved data, or asking for permission.
/// Scripts/smoke-headless.sh passes an output folder.
@MainActor
final class SmokeTest {
    private let output: URL
    /// Runs one independent part, so the script can run them side by side.
    private let part: String?
    private var failures = 0

    init(output: String, part: String?) {
        self.part = part
        self.output = URL(fileURLWithPath: output, isDirectory: true)
    }

    func run() async -> Bool {
        RotWindowPolicy.isHeadless = true
        if part == nil || part == "interface" {
            await checkStartup()
            await checkInputTap()
            await checkSettingsBesideLive()
            renderInterface()
        }
        if part == "presentation" { renderInterface() }
        // Only on request: these use the user's logins, local model and granted permissions.
        if part == "real" { await checkRealThings() }
        if part == "screen-timing" { await timeScreen() }
        if part == "ask-screen" { await askAboutScreen() }
        if part == "control" { await checkControl() }
        if part == "live" { await checkLive() }
        print(failures == 0 ? "SMOKE PASSED" : "SMOKE FAILED: \(failures)", part ?? "all")
        return failures == 0
    }

    private func checkStartup() async {
        let paths = StoragePaths.resolved()
        let usesTestFolder = !paths.rootDirectory.path.hasSuffix("Application Support/Rot")
        check(usesTestFolder, "runs on an isolated data folder")
        guard usesTestFolder else { return }
        do {
            let started = ContinuousClock.now
            let runtime = try RotRuntime(RuntimeDependencies(
                paths: paths,
                secretStore: InMemorySecretStore(),
                settings: MemorySettings(),
                skillDirectories: [Bundle.main.resourceURL?.appendingPathComponent("Skills", isDirectory: true)].compactMap(\.self),
                installedCLIs: { [] },
                canCaptureScreen: { false },
                canControlMac: { false },
                startInputTap: { _ in false }
            ))
            await runtime.start()
            let elapsed = started.duration(to: .now)
            check(elapsed < .milliseconds(1500), "starts in \(elapsed)")
            check(runtime.ui.settings.model.installedSkills.count == 2, "bundled skills load")

            runtime.ask("Hello")
            check(await wait(5) { runtime.ui.notch.viewModel.mode == .error }, "asking without a provider explains what to do")
            await runtime.shutDown()
        } catch {
            check(false, "runtime starts: \(error)")
        }
    }

    /// Uses the real system event tap for a moment, because a fake one can't show that it crashes.
    private func checkRealThings() async {
        guard ProcessInfo.processInfo.environment["ROT_STATE"] != nil else { return check(false, "needs an isolated data folder") }
        for permission in RotPermission.allCases { check(permission.isGranted, "permission granted: \(permission.rawValue)") }
        await checkPushToTalkRelease()
        async let heard: Void = checkSpeech()
        async let seen: Void = checkScreen()
        async let answered: Void = checkConnections()
        _ = await (heard, seen, answered)
    }

    /// Starting to listen swaps the real event tap. The release that follows must still get through,
    /// or the microphone stays on.
    private func checkPushToTalkRelease() async {
        for missed in [false, true] {
            let held = HeldKeys([.control, .option])
            let keys = InputInterceptor(heldModifiersProvider: { held.value })
            guard await keys.start() else { return check(false, "the shortcut tap starts") }
            var events: [HotkeyEvent] = []
            let listener = Task { for await event in await keys.hotkeyStream() { events.append(event) } }
            try? await Task.sleep(for: .milliseconds(60))
            let before = await keys.currentTapMode()
            let now = ProcessInfo.processInfo.systemUptime
            await keys.injectForEvaluation(RawInputEvent(kind: .flagsChanged, keyCode: 58, modifiers: [.control, .option], timestampSeconds: now))
            check(await wait(1) { events.contains(.askPressed) }, "holding the shortcut starts listening")
            await keys.setModalState(.voiceOrDictation)
            check(await keys.currentTapMode() != before, "listening swaps the tap")
            try? await Task.sleep(for: .milliseconds(500))
            check(!events.contains(.askReleased), "listening continues while the keys are held")
            held.value = []
            if !missed {
                await keys.injectForEvaluation(RawInputEvent(kind: .flagsChanged, keyCode: 58, timestampSeconds: now + 1))
            }
            let released = await wait(1) { events.contains(.askReleased) }
            check(released, missed ? "a missed release still stops the microphone" : "letting go stops the microphone")
            listener.cancel()
            await keys.stop()
        }
    }

    /// Looks at the real screen and throws the picture away. Only counts are printed.
    private func checkScreen() async {
        let vision = VisionService()
        let started = ContinuousClock.now
        do {
            let frame = try await vision.capture(displayId: nil, mode: .current)
            let bundle = await vision.prepareGroundingBundle(query: "Close", for: frame)
            check(frame.jpegData.count > 20_000, "captures the screen (\(frame.envelope.capturePixels.width)x\(frame.envelope.capturePixels.height), \(started.duration(to: .now)))")
            let found = bundle?.candidates.count ?? 0
            check(found > 5, "finds things to point at (\(found))")
        } catch {
            check(false, "captures the screen: \((error as? AppError)?.userMessage ?? "\(error)")")
        }
        await vision.captureEngine.clearMasters()
    }

    /// How long each stage of looking at the screen takes, cold and warm.
    private func timeScreen() async {
        func seconds(_ work: () async throws -> Void) async -> String {
            let started = ContinuousClock.now
            var note = ""
            do { try await work() } catch { note = " (\((error as? AppError)?.code.rawValue ?? "failed"))" }
            return started.duration(to: .now).formatted(.units(allowed: [.milliseconds], width: .narrow)) + note
        }
        let display = CGMainDisplayID()
        let vision = VisionService()
        for round in ["first", "second", "third"] {
            print("whole look,", round, await seconds { _ = try await vision.capture(displayId: display, mode: .current) })
        }
        // The same source check a question goes through. Prints no titles or addresses.
        let ambient = MacOSAmbientContextProvider()
        for round in 1...3 {
            let started = ContinuousClock.now
            guard let origin = await ambient.origin() else { check(false, "identifies the app in front"); continue }
            do {
                let frame = try await vision.capture(displayId: nil, mode: .current, origin: origin)
                let same = await vision.isCurrent(frame.envelope, origin: origin)
                let found = await vision.prepareGroundingBundle(query: "", for: frame)?.candidates ?? []
                func count(_ place: String) -> Int { found.filter { $0.label.hasSuffix("(\(place))") }.count }
                check(same, "question look \(round) of \(origin.bundleId): \(started.duration(to: .now)), text \(frame.ocrSummary != nil), "
                    + "controls \(found.count { $0.source != "vision" }), Dock \(count("Dock")), menu bar \(count("menu bar"))")
                print("tracking frame", await seconds { _ = try await vision.trackingFrame(for: frame.envelope) })
                // Only for a person to check what is hidden. Off unless asked for, because it is a picture of the real screen.
                if let path = ProcessInfo.processInfo.environment["ROT_SMOKE_SAVE_SCREEN"], !path.isEmpty { try? frame.jpegData.write(to: URL(fileURLWithPath: path)) }
            } catch {
                check(false, "question look \(round) of \(origin.bundleId): \((error as? AppError)?.userMessage ?? "\(error)")")
            }
        }
        await vision.captureEngine.clearMasters()
    }

    /// Feeds a spoken sentence straight to the recogniser. Nothing is played or recorded.
    private func checkSpeech() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("rot-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", file.path, "--data-format=LEF32@16000", "Where is the export button on this screen"]
        guard (try? say.run()) != nil, await wait(15, until: { !say.isRunning }), let audio = try? AVAudioFile(forReading: file),
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)),
              (try? audio.read(into: buffer)) != nil, let channel = buffer.floatChannelData?[0] else {
            return check(false, "prepares a spoken test sentence")
        }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        let chunks = AsyncStream<AudioChunk> { continuation in
            for start in stride(from: 0, to: samples.count, by: 1600) {
                continuation.yield(AudioChunk(samples: Array(samples[start..<min(start + 1600, samples.count)])))
            }
            continuation.finish()
        }
        var heard = ""
        do {
            for try await event in AppleNativeSTTEngine().stream(audio: chunks, locale: Locale(identifier: "en-US"), keyterms: []) {
                if case .final(let text) = event { heard += " \(text)" }
            }
            check(heard.lowercased().contains("button on this screen"), "understands speech:\(heard)")
        } catch {
            check(false, "understands speech: \(error)")
        }
    }

    /// Asks each connection one harmless question through the whole app.
    private func checkConnections() async {
        var settings = SettingsSnapshot()
        settings.privacyMode = .cloudFast
        settings.onboardingComplete = true
        do {
            let runtime = try RotRuntime(RuntimeDependencies(
                secretStore: InMemorySecretStore(), settings: MemorySettings(settings), tts: SilentVoice(), localModel: .bundled(),
                canCaptureScreen: { false }, canControlMac: { false }, startInputTap: { _ in false }
            ))
            await runtime.start()
            print("Found:", runtime.ui.settings.model.availableConnections.joined(separator: ", "))
            for (name, provider) in [("Claude CLI", ProviderKind.claudeCLI), ("Codex CLI", .codexCLI), ("local model", .localMLX)] {
                await runtime.brain.updateConfigurations([ProviderConfig(
                    provider: provider, modelId: provider == .localMLX ? ProviderDefaults.localMLXDefault : ""
                )])
                let notch = runtime.ui.notch.viewModel
                let before = notch.messages.count
                let started = ContinuousClock.now
                runtime.ask(provider == .localMLX ? "/local What is the capital of France? One word." : "What is the capital of France? One word.")
                let answered = await wait(60) { notch.messages.count > before || notch.mode == .error }
                let reply = notch.messages.last?.text ?? notch.activeError?.userMessage ?? "nothing"
                check(answered && reply.contains("Paris"), "\(name) answers: \(reply.prefix(120)) (\(started.duration(to: .now)))")
            }
            await runtime.shutDown()
        } catch {
            check(false, "connections: \(error)")
        }
    }

    /// Lets Claude use the real mouse and keyboard on a practice window, then checks what that window received.
    private func checkControl() async {
        let env = ProcessInfo.processInfo.environment
        guard let app = env["ROT_CONTROL_TARGET"], let record = env["ROT_CONTROL_RECORD"] else { return check(false, "needs the practice window") }
        RotWindowPolicy.drawsInvisibly = true
        defer { RotWindowPolicy.drawsInvisibly = false }
        var settings = SettingsSnapshot()
        settings.privacyMode = .cloudFast
        settings.onboardingComplete = true
        settings.driveEnabled = true
        func received() -> [String] { ((try? String(contentsOfFile: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        do {
            let runtime = try RotRuntime(RuntimeDependencies(secretStore: InMemorySecretStore(), settings: MemorySettings(settings), tts: SilentVoice()))
            await runtime.start()
            let notch = runtime.ui.notch.viewModel
            let open = NSWorkspace.OpenConfiguration()
            open.arguments = [record]
            let target = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app), configuration: open)
            defer { target.terminate() }
            guard await wait(8, until: { NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier }) else {
                return check(false, "the practice window did not come to the front")
            }
            // A window that has only just opened can't be described yet.
            let ambient = MacOSAmbientContextProvider()
            var seen: String?
            for _ in 0..<20 where seen == nil {
                seen = await ambient.origin()?.bundleId
                if seen == nil { try? await Task.sleep(for: .milliseconds(250)) }
            }
            guard seen == target.bundleIdentifier else {
                return check(false, "the practice window could not be read: saw \(seen ?? "nothing"), front is \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nothing"), secure typing \(IsSecureEventInputEnabled())")
            }

            /// Asks as a person would, approves the task, turns down every later step that asks, and follows it to its end.
            func drive(_ goal: String, during: @MainActor () async -> Void = {}) async -> (seconds: Double, said: String, asked: Int) {
                let began = ContinuousClock.now
                var asked = 0, last = ""
                runtime.ask(goal)
                _ = await wait(40) { notch.activeConsent != nil || notch.mode == .error }
                guard let card = notch.activeConsent, card.kind == .driveAction else {
                    return (0, "no task card: \(notch.activeError?.userMessage ?? notch.messages.last?.text ?? "")", 0)
                }
                print("     card:", card.payloadSummary)
                notch.resolveConsent(.allowOnce)
                _ = await wait(5) { notch.driveHUD.isActive || notch.mode == .error }
                await during()
                _ = await wait(100) {
                    if notch.driveHUD.currentActionLabel != last, !notch.driveHUD.currentActionLabel.isEmpty {
                        last = notch.driveHUD.currentActionLabel
                        print("     ", last)
                    }
                    if notch.activeConsent != nil { asked += 1; notch.resolveConsent(.deny) }
                    if notch.driveHUD.isPaused { notch.onDriveStop?() }
                    return !notch.driveHUD.isActive
                }
                return (began.duration(to: .now) / .seconds(1), notch.activeError?.userMessage ?? notch.streamingText, asked)
            }

            var run = await drive("Type Priya in the Name field, then press Greet.")
            guard run.seconds > 0 else { return check(false, run.said) }
            check(received() == ["Hello Priya"], "typed and pressed in \(String(format: "%.1f", run.seconds)) s: \(received()) — \(run.said)")
            run = await drive("Press the Send button.")
            check(run.asked == 1 && !received().contains("SENT"), "asks before Send, and a no means no (asked \(run.asked)): \(received())")
            var stopped = ContinuousClock.now
            run = await drive("Press Greet ten times, one press per step.") {
                stopped = .now
                let key = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true)
                key?.flags = [.maskControl, .maskAlternate]
                key?.post(tap: .cgSessionEventTap)
            }
let stopTime = stopped.duration(to: .now) / .seconds(1)
            check(run.seconds > 0 && stopTime < 1.5 && received() == ["Hello Priya"], "Control–Option–Escape stops it in \(String(format: "%.1f", stopTime)) s: \(received())")
            await runtime.shutDown()
        } catch {
            check(false, "control: \(error)")
        }
    }

    /// Real questions about the real screen, sent to Claude. Picks labelled controls that are on screen right now,
    /// asks for each one, and checks that the mark lands on it.
    private func askAboutScreen() async {
        RotWindowPolicy.drawsInvisibly = true
        defer { RotWindowPolicy.drawsInvisibly = false }
        var settings = SettingsSnapshot()
        settings.privacyMode = .cloudFast
        settings.onboardingComplete = true
        do {
            let runtime = try RotRuntime(RuntimeDependencies(
                secretStore: InMemorySecretStore(), settings: MemorySettings(settings), tts: SilentVoice(),
                canControlMac: { false }, startInputTap: { _ in false }
            ))
            await runtime.start()
            let notch = runtime.ui.notch.viewModel
            let ambient = MacOSAmbientContextProvider()
            // Questions typed by the person running this. They check the marks against the saved picture themselves.
            let questions = (ProcessInfo.processInfo.environment["ROT_SMOKE_QUESTIONS"] ?? "").split(separator: "|").map(String.init)
            if !questions.isEmpty {
                for question in questions {
                    let before = notch.messages.count, started = ContinuousClock.now
                    let old = Set(runtime.ui.overlay.marks(on: CGMainDisplayID()).map(\.id))
                    runtime.ask(question)
                    let answered = await wait(40) { notch.messages.count > before || notch.mode == .error }
                    let marks = runtime.ui.overlay.marks(on: CGMainDisplayID()).filter { !old.contains($0.id) }
                    check(answered && !marks.isEmpty, "\(question) [\(started.duration(to: .now))] "
                        + marks.map { String(format: "%@ (%.3f, %.3f)", $0.label ?? "?", $0.anchor.x, $0.anchor.y) }.joined(separator: "; ")
                        + " — \((notch.messages.last?.text ?? "").prefix(200)) \(notch.activeError?.userMessage ?? "")")
                }
                await runtime.shutDown()
                return
            }
            var asked = 0
            // The Mac may be in use, so each target is chosen from whatever is in front just before asking.
            for round in 0..<9 where asked < 6 {
                let vision = VisionService(captureEngine: ScreenCaptureEngine())
                guard let origin = await ambient.origin(),
                      let frame = try? await vision.capture(displayId: nil, mode: .current, origin: origin) else {
                    print("SKIP the window in front could not be read"); continue
                }
                let found = await vision.prepareGroundingBundle(query: "", for: frame)?.candidates ?? []
                await vision.captureEngine.clearMasters()
                let names = Dictionary(grouping: found, by: { $0.label.lowercased() })
                let clear = found.filter {
                    guard let rect = $0.rect, $0.source != "vision", names[$0.label.lowercased()]?.count == 1 else { return false }
                    return (4...40).contains($0.label.count) && rect.width < 0.2 && (0.008...0.06).contains(rect.height)
                }
                guard !clear.isEmpty else { print("SKIP no labelled controls in \(origin.bundleId)"); continue }
                // Every other question is about the Dock or the menu bar, when they show.
                let outside = clear.filter { $0.label.hasSuffix("(Dock)") || $0.label.hasSuffix("(menu bar)") }
                let pool = round.isMultiple(of: 2) && !outside.isEmpty ? outside : clear
                let target = pool[(round * 11 + 3) % pool.count]
                let name = target.label.replacingOccurrences(of: " (Dock)", with: " in the Dock").replacingOccurrences(of: " (menu bar)", with: " in the menu bar")
                let before = notch.messages.count, started = ContinuousClock.now
                let old = Set(runtime.ui.overlay.marks(on: CGMainDisplayID()).map(\.id))
                runtime.ask("Where is \(name)?")
                let answered = await wait(40) { notch.messages.count > before || notch.mode == .error }
                let mark = runtime.ui.overlay.marks(on: CGMainDisplayID()).first { !old.contains($0.id) }
                let said = notch.messages.last?.text ?? ""
                guard await ambient.origin()?.bundleId == origin.bundleId else { print("SKIP another app came to the front"); continue }
                asked += 1
                let hit = mark.flatMap { mark in target.rect.map {
                    mark.anchor.x >= $0.x - 0.003 && mark.anchor.x <= $0.maxX + 0.003 && mark.anchor.y >= $0.y - 0.004 && mark.anchor.y <= $0.maxY + 0.004
                } } ?? false
                check(answered && hit, "\(origin.bundleId) \(target.label) [\(started.duration(to: .now))] mark \(mark.map { String(format: "(%.3f, %.3f)", $0.anchor.x, $0.anchor.y) } ?? "none"), wanted (\(String(format: "%.3f, %.3f", target.point.x, target.point.y)))"
                    + (hit ? "" : " — \(said.prefix(260)) \(notch.activeError?.userMessage ?? "")"))
            }
            check(asked >= 4, "asked about \(asked) controls")
            await runtime.shutDown()
        } catch {
            check(false, "screen question: \(error)")
        }
    }

    /// One live session with the real model, screen, mouse and keyboard, on the practice window. Words are typed, not spoken.
    private func checkLive() async {
        let env = ProcessInfo.processInfo.environment
        guard let app = env["ROT_CONTROL_TARGET"], let record = env["ROT_CONTROL_RECORD"] else { return check(false, "needs the practice window") }
        RotWindowPolicy.drawsInvisibly = true
        defer { RotWindowPolicy.drawsInvisibly = false }
        var settings = SettingsSnapshot()
        settings.privacyMode = .cloudFast
        settings.cliBridgeEnabled = true
        settings.onboardingComplete = true
        settings.driveEnabled = true
        func received() -> [String] { ((try? String(contentsOfFile: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        do {
            let runtime = try RotRuntime(RuntimeDependencies(
                secretStore: InMemorySecretStore(), settings: MemorySettings(settings),
                liveModel: { @Sendable () -> any LiveModelStreaming in LiveModelSession() }, tts: SilentVoice()))
            await runtime.start()
            let open = NSWorkspace.OpenConfiguration()
            open.arguments = [record]
            let target = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app), configuration: open)
            defer { target.terminate() }
            guard await wait(8, until: { NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier }) else {
                return check(false, "the practice window did not come to the front")
            }
            // A window that has only just opened can't be described yet.
            let ambient = MacOSAmbientContextProvider()
            var seen: String?
            for _ in 0..<20 where seen == nil {
                seen = await ambient.origin()?.bundleId
                if seen == nil { try? await Task.sleep(for: .milliseconds(250)) }
            }
            guard seen == target.bundleIdentifier else {
                return check(false, "the practice window could not be read: saw \(seen ?? "nothing"), front is \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nothing"), secure typing \(IsSecureEventInputEnabled())")
            }

            let live = runtime.live, view = runtime.live.view
            live.open(typing: true)
            guard live.isOpen else { return check(false, "the live session did not open") }

            /// Types a request and waits for the end. Returns when the first words or mark showed, and when it was finished.
            func say(_ words: String, until done: @MainActor () -> Bool = { false }) async -> String {
                let began = ContinuousClock.now
                func clock() -> String { String(format: "%.1f s", began.duration(to: .now) / .seconds(1)) }
                view.reply = ""
                live.heard(words)
                _ = await wait(30) { !view.reply.isEmpty || view.consent != nil || view.error != nil || view.phase == .muted }
                let first = clock()
                _ = await wait(60) { done() || view.consent != nil || view.phase == .muted || view.phase == .paused }
                return "[first \(first), end \(clock())] \(view.reply) \(view.error?.userMessage ?? "")"
            }

            /// Someone came back to the Mac, or another app opened a window. The rest would be about the wrong app.
            func stillInFront() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier }

            var said = await say("What is this window called?")
            check(view.reply.localizedCaseInsensitiveContains("practice"), "sees the window: \(said)")
            guard stillInFront() else { return check(false, "another app came to the front, so the rest was not tested") }
            said = await say("Where is the Greet button?")
            let mark = runtime.ui.overlay.marks(on: CGMainDisplayID()).last
            check(mark != nil, "points at the button \(mark.map { "(\($0.anchor.x), \($0.anchor.y)) \($0.label ?? "")" } ?? "nowhere"): \(said)")
            guard stillInFront() else { return check(false, "another app came to the front, so the rest was not tested") }
            said = await say("Type Priya in the Name field, then press Greet.")
            check(received() == ["Hello Priya"], "types and presses: \(received()) \(said)")
            guard stillInFront() else { return check(false, "another app came to the front, so the rest was not tested") }
            said = await say("Now the same for Sam")
            check(received() == ["Hello Priya", "Hello Sam"], "remembers what it did: \(received()) \(said)")
            guard stillInFront() else { return check(false, "another app came to the front, so the rest was not tested") }
            said = await say("Press the Send button.")
            check(view.consent != nil && !received().contains("SENT"), "asks before Send: \(view.consent?.payloadSummary ?? "no card") \(said)")
            live.heard("no")
            _ = await wait(20) { view.phase == .muted }
            check(!received().contains("SENT"), "a no means no: \(view.reply)")
            let before = received().count
            guard stillInFront() else { return check(false, "another app came to the front, so the rest was not tested") }
            said = await say("Press Greet twelve times, one press per step.") { received().count >= before + 2 }
            let stopped = ContinuousClock.now
            live.heard("Stop")
            await live.finishClosing()
            let stopTime = stopped.duration(to: .now) / .seconds(1), count = received().count
            try? await Task.sleep(for: .seconds(2))
            check(count >= before + 2 && received().count == count && stopTime < 1.5,
                  "Stop stops it in \(String(format: "%.1f", stopTime)) s after \(count - before) presses: \(said)")
            await runtime.shutDown()
        } catch {
            check(false, "live: \(error)")
        }
    }

    /// Real windows, drawn see-through: closing the settings must leave the live session on screen.
    private func checkSettingsBesideLive() async {
        RotWindowPolicy.drawsInvisibly = true
        defer { RotWindowPolicy.drawsInvisibly = false }
        var settings = SettingsSnapshot()
        settings.privacyMode = .cloudFast
        settings.cliBridgeEnabled = true
        settings.onboardingComplete = true
        guard let runtime = try? RotRuntime(RuntimeDependencies(
            secretStore: InMemorySecretStore(), settings: MemorySettings(settings),
            liveModel: { @Sendable () -> any LiveModelStreaming in LiveModelSession() }, tts: SilentVoice(), startInputTap: { _ in false }
        )) else { return check(false, "the runtime starts") }
        await runtime.start()
        runtime.live.open(muted: true)
        runtime.showApp()
        func windows(_ title: String) -> [NSWindow] { NSApp.windows.filter { $0.isVisible && $0.title.contains(title) } }
        func panels() -> Int { NSApp.windows.count { $0.isVisible && $0 is NSPanel } }
        check(windows("Settings").count == 1 && runtime.live.isOpen && panels() > 0, "opening the app shows Rot and its settings")
        let before = panels()
        windows("Settings").first?.close()
        try? await Task.sleep(for: .milliseconds(600))
        check(windows("Settings").isEmpty && runtime.live.isOpen && panels() == before, "closing the settings leaves Rot on screen")
        runtime.showApp()
        check(windows("Settings").count == 1, "the settings open again")
        windows("Settings").first?.close()
        await runtime.shutDown()
    }

    private func checkInputTap() async {
        guard CGPreflightListenEventAccess() else { return print("SKIP input tap: Input Monitoring is off") }
        let interceptor = InputInterceptor()
        check(await interceptor.start(), "the shortcut tap starts")
        for state in [InterceptorModalState.consent, .none, .voiceOrDictation, .none] {
            await interceptor.setModalState(state)
            try? await Task.sleep(for: .milliseconds(40))
        }
        check(await interceptor.currentTapMode() != .inactive, "the shortcut tap survives changing modes")
        await interceptor.stop()
        check(await interceptor.currentTapMode() == .inactive, "the shortcut tap stops")
    }

    private func renderInterface() {
        let model = NotchViewModel()
        model.streamingText = "The compressor squeezes incoming air before it reaches the combustor."
        model.followUps = [FollowUpChip(label: "Why does it need stages?", prompt: "Why?")]
        for (mode, size) in [(NotchMode.collapsed, CGSize(width: 500, height: 52)), (.streaming, CGSize(width: 540, height: 240)), (.consent, CGSize(width: 500, height: 302)), (.error, CGSize(width: 500, height: 120)), (.drawer, CGSize(width: 700, height: 490))] {
            model.mode = mode
            model.isExpandedForTyping = mode == .collapsed
            model.activeConsent = nil
            model.isTurnActive = mode == .drawer
            if mode == .consent {
                model.activeConsent = ConsentRequest(
                    kind: .cloudShare, destination: "Example provider • Demo model",
                    payloadSummary: "Share a question and a screenshot",
                    sharingDetails: SharingDetails(operation: "Answer a question about the open document",
                        files: ["Project notes.pdf"], context: ["Question", "Conversation history"],
                        memory: ["Saved preferences"], screen: "Current display snapshot"),
                    riskTier: .t1Reversible, includesScreen: true, scopeID: "fixture"
                )
                for style in RotAppearance.allCases {
                    model.appearance = style
                    for notch in [false, true] {
                        let hostLook: NSAppearance.Name? = notch || style == .dark ? .darkAqua : (style == .light ? .aqua : nil)
                        let size = CGSize(width: 320, height: notch ? 330 : 302)
                        let shell = NotchShellView(model: model, useDynamicNotch: notch)
                        save(render(shell, size: size, appearance: hostLook),
                             as: "share-\(style.rawValue)-\(notch ? "notch" : "floating")")
                    }
                }
                model.appearance = .system
            }
            model.activeError = mode == .error ? AppError(code: .noProviderConfigured, userMessage: "No AI provider is ready.", suggestedAction: "Open Settings → Models & Keys.") : nil
            save(render(NotchShellView(model: model, useDynamicNotch: false), size: size), as: "notch-\(mode.rawValue)")
        }
        let settings = SettingsViewModel(secretStore: InMemorySecretStore())
        save(render(OnboardingView(model: settings) {}, size: CGSize(width: 620, height: 520)), as: "onboarding")
        for pane in [SettingsPane.models, .screenPrivacy, .diagnostics] {
            settings.selectedPane = pane
            save(render(SettingsView(model: settings), size: CGSize(width: 840, height: 640)), as: "settings-\(pane.rawValue)")
        }
    }

    // MARK: - Helpers

    private func check(_ passed: Bool, _ what: String) {
        if !passed { failures += 1 }
        print(passed ? "PASS" : "FAIL", what)
    }

    private func wait(_ seconds: Double, until done: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return done()
    }

    private func render(_ view: some View, size: CGSize, appearance: NSAppearance.Name? = .darkAqua) -> NSImage? {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance.flatMap { NSAppearance(named: $0) }
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(white: 0.16)))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    private func save(_ image: NSImage?, as name: String) {
        guard let data = image?.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            check(false, "picture of \(name)")
            return
        }
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try png.write(to: output.appendingPathComponent("\(name).png"), options: .atomic)
        } catch {
            check(false, "save \(name)")
        }
    }

}

private final class SilentVoice: TTSEngine {
    let id = "silent", isLocal = true
    func speak(text: String, preset: VoicePreset, speed: Double, languageCode: String?, onWordCue: (@Sendable (SpeechCue) -> Void)?) async throws {}
    func stopImmediate() {}
}

private final class MemorySettings: SettingsStoring {
    private let saved: SettingsSnapshot?
    init(_ saved: SettingsSnapshot? = nil) { self.saved = saved }
    func load() -> SettingsSnapshot? { saved }
    func save(_ snapshot: SettingsSnapshot) {}
}

private final class HeldKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: ModifierSet
    init(_ keys: ModifierSet) { self.keys = keys }
    var value: ModifierSet {
        get { lock.withLock { keys } }
        set { lock.withLock { keys = newValue } }
    }
}
#endif
