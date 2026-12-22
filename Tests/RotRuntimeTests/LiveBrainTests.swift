import AppKit
import RotBrain
import RotCore
import RotPlatform
@testable import RotRuntime
import RotUI
import RotVoice
import Foundation
import SwiftUI
import Testing

private actor GridModel: LiveModelStreaming {
    nonisolated var usesGrid: Bool { true }
    private let reply: [LiveCommand]
    private(set) var turns: [LiveModelTurn] = []
    init(_ reply: [LiveCommand]) { self.reply = reply }
    func warmUp() async {}
    func send(_ turn: LiveModelTurn) async -> AsyncThrowingStream<LiveCommand, any Error> {
        turns.append(turn)
        return AsyncThrowingStream { output in reply.forEach { output.yield($0) }; output.finish() }
    }
    func interrupt() async {}
    func end() async {}
}

@MainActor @Suite("Choice of model", .serialized)
struct LiveBrainTests {
    private func sound(_ seconds: Double) -> Data { Data(repeating: 0, count: Int(seconds * LiveSpeech.sampleRate) * 2) }

    @Test func geminiNeedsOnlyItsKey() async throws {
        for (keys, ready) in [(["api.gemini": "test-key"], true), ([:], false)] {
            let h = try await Harness([], keys: keys) {
                $0.privacyMode = .cloudFast
                $0.liveBrain = .gemini
            }
            #expect(h.runtime.canGoLive == ready)
            await h.close()
        }
    }

    @Test func nothingGoesLiveWithoutLeaveToShare() async throws {
        let h = try await Harness([]) { $0.privacyMode = .perTurnConfirm; $0.liveBrain = .gemini }
        #expect(!h.runtime.canGoLive)
        await h.close()
    }

    @Test func codexNeedsItsProgram() async throws {
        for (clis, ready) in [(["Codex CLI"], true), (["Claude CLI"], false)] {
            let h = try await Harness([], clis: clis) {
                $0.privacyMode = .cloudFast
                $0.cliBridgeEnabled = true
                $0.liveBrain = .codex
            }
            #expect(h.runtime.canGoLive == ready)
            await h.close()
        }
    }

    @Test func settingsFromBeforeTheChoiceStillMeanClaude() throws {
        let old = try JSONDecoder().decode(SettingsSnapshot.self, from: JSONEncoder().encode(SettingsSnapshot()))
        #expect(old.liveBrain == nil)
        let model = SettingsViewModel(secretStore: InMemorySecretStore(seed: [:]))
        model.restore(old)
        #expect(model.liveBrain == .claude)
    }

    @Test func aModelsOwnVoiceIsHeardShownAndStopped() async throws {
        let voice = LiveVoice(engine: RecordingSpeaker())
        var captions: [LiveCaption?] = [], shown = ""
        voice.onCaption = { captions.append($0) }
        voice.play(LiveSpeech(text: "One two ", audio: sound(0.3))) { shown = $0 }
        voice.play(LiveSpeech(text: "three four.", audio: sound(0.3))) { shown = $0 }
        voice.play(LiveSpeech(isLast: true)) { shown = $0 }
        #expect(voice.isSpeaking && shown == "One two three four.")
        let deadline = ContinuousClock.now + .seconds(4)
        while voice.isSpeaking, .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!voice.isSpeaking && captions.last == .some(nil))
        #expect(captions.contains { ($0?.spoken ?? 0) >= 2 })

        voice.play(LiveSpeech(text: "A long story", audio: sound(5))) { shown = $0 }
        #expect(voice.isSpeaking)
        voice.stop()
        #expect(!voice.isSpeaking)
        voice.play(LiveSpeech(text: "Fresh", audio: sound(0.1))) { shown = $0 }
        #expect(shown == "Fresh")
        voice.stop()

        voice.isOn = false
        voice.play(LiveSpeech(text: "Only ", audio: sound(1))) { shown = $0 }
        voice.play(LiveSpeech(text: "words", audio: sound(1))) { shown = $0 }
        #expect(!voice.isSpeaking && shown == "Only words")
    }

    @Test(.enabled(if: BuildFeatures.drive)) func gridCoordinatesLandInTheRightPlace() async throws {
        let model = GridModel([.speech(LiveSpeech(text: "There", audio: sound(0.05), isLast: true)),
                               .step(["action": .string("click"), "intent": .string("click it"), "coord": .array([.double(200), .double(800)])]), .done])
        let h = try await Harness([], live: model, hears: true) {
            $0.privacyMode = .cloudFast
            $0.cliBridgeEnabled = true
            $0.driveEnabled = true
        }
        h.runtime.live.open(typing: true)
        h.runtime.live.heard("Click that")
        // A fifth across and four fifths down a display of 1000 by 500. As pixels of its picture it would be off the bottom.
        await h.until { await h.sink.actions.isEmpty == false }
        let actions = await h.sink.actions, problem = h.runtime.live.view.error?.userMessage
        #expect(actions == ["click 200,400"], "\(problem ?? "no error")")
        await h.close()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ROT_LIVE_PICS"] != nil)) func picturesOfTheChoice() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ROT_LIVE_PICS"]!)
        for brain in LiveBrain.allCases {
            let model = SettingsViewModel(secretStore: InMemorySecretStore(seed: [:]))
            model.liveBrain = brain
            model.privacyMode = .cloudFast
            model.availableConnections = ["Claude CLI"]
            let view = NSHostingView(rootView: OnboardingView(model: model, step: 2) {}.background(Color(nsColor: .windowBackgroundColor)))
            view.frame = NSRect(x: 0, y: 0, width: 620, height: 600)
            view.layoutSubtreeIfNeeded()
            let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("choice-\(brain.rawValue).png"))
        }
    }
}
