import RotContext
import RotBrain
import RotCore
import RotPlatform
@testable import RotRuntime
import RotUI
import Foundation
import Testing
import os

@MainActor
@Suite("Destination boundaries", .serialized)
struct TurnRouteTests {
    @Test func localAnswerAndLaterCloudTurnNeverShareTheMarker() async throws {
        let local = ScriptedClient(.localMLX) { _ in [.textDelta("ORANGEMARKER is a toy.")] }
        let remote = ScriptedClient(.gemini) { _ in [.textDelta("Public answer")] }
        let h = try await Harness([local, remote]) {
            $0.privacyMode = .cloudFast
            $0.localMLXEnabled = true
            $0.screenContext = .off
        }
        await h.askAndFinish("/local Show me ORANGEMARKER")
        #expect(local.requests.count == 1)
        #expect(h.finalText == "ORANGEMARKER is a toy.")
        #expect(local.requests.last?.text.contains("ORANGEMARKER") == true)
        #expect(remote.requests.isEmpty)
        await h.askAndFinish("Hello")
        #expect(h.finalText == "Public answer")
        #expect(remote.requests.count == 1)
        #expect(remote.requests.first?.text.contains("ORANGEMARKER") == false)
        await h.close()
    }

    @Test func localWebOfferAndForcedResearchAreRefused() async throws {
        let local = ScriptedClient(.localMLX) { _ in
            [call("web_research", #"{"spoken_intro":"Searching","query":"private"}"#)]
        }
        let h = try await Harness([local], keys: [:]) {
            $0.privacyMode = .localOnly
            $0.localMLXEnabled = true
            $0.screenContext = .off
        }
        await h.askAndFinish("Look it up")
        #expect(local.requests.first?.offers("web_research") == false)
        #expect(local.requests.first?.enableWebSearch == false)
        #expect(h.error?.code == .privacyBlocked)
        await h.askAndFinish("/research private")
        #expect(local.requests.count == 1)
        #expect(h.events.count { if case .turnError(let e) = $0 { e.code == .privacyBlocked } else { false } } == 2)
        await h.close()
    }

    @Test func searchDenialStopsRepeatedToolCalls() async throws {
        let search = call("web_research", #"{"spoken_intro":"Searching","query":"private"}"#)
        let client = ScriptedClient(.gemini) { _ in [search, search] }
        let h = try await Harness([client], keys: ["api.gemini": "fake", "search.tavily.api_key": "fake"]) {
            $0.privacyMode = .perTurnConfirm
            $0.screenContext = .off
        }
        h.runtime.ask("Look up a toy")
        #expect(await h.until { h.notch.activeConsent != nil })
        h.notch.resolveConsent(.allowOnce)
        let presented = await h.until { h.notch.activeConsent?.destination.contains("web search") == true }
        #expect(presented)
        if presented { h.notch.resolveConsent(.deny) }
        #expect(await h.until { h.error?.code == .consentDenied })
        #expect(client.requests.count == 1)
        #expect(h.events.count { if case .consentRequest = $0 { true } else { false } } == 2)
        await h.close()
    }

    @Test(.timeLimit(.minutes(1))) func changedEndpointCannotInheritApproval() async throws {
        let captured = OSAllocatedUnfairLock<TurnRoute?>(initialState: nil)
        let client = ScriptedClient(.gemini) { _ in [.textDelta("Approved")] }
        let config = ProviderConfig(id: "same", provider: .gemini, modelId: "model")
        let bus = EventBus()
        let store = InMemorySecretStore(seed: ["api.gemini": "fake"])
        let brain = BrainService(eventBus: bus, secretStore: store,
            configurations: [config], clients: [.gemini: client], consentHandler: { _, present in await present(); return .allowOnce },
            onRoute: { route in captured.withLock { $0 = route }; return true })
        let stream = await bus.subscribe()
        _ = try await brain.submitTurn(BrainTurnRequest(
            turnId: .new(), sessionId: "only", prompt: "Approve", screenContext: .off, privacyMode: .perTurnConfirm
        ))
        for await event in stream {
            if case .turnEnd = event.event { break }
            if case .turnError = event.event { Issue.record("The approved control failed"); return }
        }
        let route = try #require(captured.withLock { $0 })
        let control = try await brain.complete(role: .research, privacyMode: .perTurnConfirm, route: route,
            systemPrompt: "", text: "Child", tools: { _ in [] })
        #expect(control.text == "Approved")
        try await store.set(account: "api.gemini", secret: "other")
        await #expect(throws: AppError.self) {
            _ = try await brain.complete(role: .research, privacyMode: .perTurnConfirm, route: route,
                systemPrompt: "", text: "Changed account", tools: { _ in [] })
        }
        try await store.set(account: "api.gemini", secret: "fake")
        await brain.updateConfigurations([ProviderConfig(id: "same", provider: .gemini, modelId: "model",
            endpointOverride: "https://example.invalid")])
        await #expect(throws: AppError.self) {
            _ = try await brain.complete(role: .research, privacyMode: .perTurnConfirm, route: route,
                systemPrompt: "", text: "Child", tools: { _ in [] })
        }
        #expect(client.requests.count == 2)
    }
}

private struct LockedSecrets: SecretStoring {
    func get(account: String) throws -> String? {
        if account == "api.gemini" { throw AppError(code: .storageFailed, userMessage: "private detail") }
        return "secondary"
    }
    func set(account: String, secret: String) throws {}
    func delete(account: String) throws {}
    func contains(account: String) -> Bool { true }
    func listAccounts() -> [String] { [] }
}

extension TurnRouteTests {
    @Test(.timeLimit(.minutes(1))) func credentialReadErrorCannotSelectAnotherCloud() async throws {
        let bus = EventBus()
        let first = ScriptedClient(.gemini) { _ in [.textDelta("First")] }
        let second = ScriptedClient(.anthropic) { _ in [.textDelta("Second")] }
        let service = BrainService(eventBus: bus, secretStore: LockedSecrets(), clients: [.gemini: first, .anthropic: second])
        let events = await bus.subscribe()
        _ = try await service.submitTurn(BrainTurnRequest(sessionId: "s", prompt: "Question", screenContext: .off, privacyMode: .cloudFast))
        for await event in events {
            if case .turnError(let error) = event.event {
                #expect(error.code == .providerAuthFailed)
                #expect(error.userMessage.contains("Keychain") && !error.userMessage.contains("private detail"))
                break
            }
            if case .turnEnd = event.event { Issue.record("Unexpected success"); break }
        }
        #expect(first.requests.isEmpty)
        #expect(second.requests.isEmpty)
    }

    @Test func rotatingKeyWhileCardIsVisibleStopsDispatch() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("Unexpected")] }
        let h = try await Harness([client]) { $0.privacyMode = .perTurnConfirm; $0.screenContext = .off }
        h.runtime.ask("First")
        #expect(await h.until { h.notch.activeConsent != nil })
        try await h.secrets.set(account: "api.gemini", secret: "replacement")
        h.notch.resolveConsent(.allowForSession)
        #expect(await h.until { h.error != nil || h.finalText != nil })
        #expect(client.requests.isEmpty)
        #expect(h.error != nil)
        await h.close()
    }

    @Test func fileAndAccountChangesRequireNewConsent() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("OK")] }
        let h = try await Harness([client]) { $0.privacyMode = .perTurnConfirm; $0.screenContext = .off }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("plan.txt")
        for i in 0...3 {
            if i == 1 || i == 2 {
                try "Document revision \(i)".write(to: file, atomically: true, encoding: .utf8)
                await h.runtime.attach(file)
            }
            if i == 3 {
                try await h.secrets.set(account: "api.gemini", secret: "new-key")
                await h.runtime.attach(file)
            }
            h.runtime.ask("Document \(i)")
            #expect(await h.until { h.notch.activeConsent != nil || client.requests.count > i })
            #expect(client.requests.count == i)
            #expect(h.notch.activeConsent != nil)
            if i > 0 { #expect(h.notch.activeConsent?.payloadSummary.contains("plan.txt") == true) }
            h.notch.resolveConsent(.allowForSession)
            #expect(await h.until { h.events.count { if case .turnEnd = $0 { true } else { false } } == i + 1 })
            if i == 2 { #expect(client.requests.last?.text.contains("revision 2") == true) }
        }
        await h.close()
    }

    @Test func oldErrorCannotOverwritePendingConsentButEarlyFailureIsVisible() async throws {
        let h = try await Harness([ScriptedClient(.gemini) { _ in [.textDelta("Answer")] }]) {
            $0.privacyMode = .perTurnConfirm; $0.screenContext = .off
        }
        let old = TurnID.new()
        h.runtime.ask("/drive example", turnId: old)
        #expect(await h.until { h.notch.activeError?.code == .driveBlocked })
        h.runtime.ask("Next")
        #expect(await h.until { h.notch.activeConsent != nil })
        let id = h.notch.activeConsent?.id
        await h.runtime.bus.publish(sessionId: h.runtime.sessionId, turnId: nil,
            event: .turnError(AppError(code: .internalError, userMessage: "untagged")))
        await h.runtime.bus.publish(sessionId: h.runtime.sessionId, turnId: old,
            event: .turnError(AppError(code: .internalError, userMessage: "stale")))
        await h.runtime.bus.publish(sessionId: h.runtime.sessionId, turnId: h.notch.currentTurnId, event: .followups([FollowUpChip(label: "barrier", prompt: "barrier")]))
        #expect(await h.until { h.notch.followUps.first?.label == "barrier" })
        #expect(h.notch.mode == .consent)
        #expect(h.notch.activeConsent?.id == id)
        #expect(h.notch.activeError == nil)
        h.notch.resolveConsent(.deny)
        await h.close()
    }
}

extension TurnRouteTests {
    @Test func delayedClickCannotAuthorizeReplacement() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("Correct")] }
        let h = try await Harness([client]) { $0.privacyMode = .perTurnConfirm; $0.screenContext = .off }
        h.runtime.ask("Old")
        #expect(await h.until { h.notch.activeConsent != nil })
        let original = try #require(h.notch.activeConsent)
        h.runtime.ask("New")
        #expect(await h.until { h.notch.activeConsent != nil && h.notch.activeConsent?.id != original.id })
        let current = try #require(h.notch.activeConsent)
        h.notch.resolveConsent(.allowForSession, id: original.id)
        #expect(h.notch.activeConsent?.id == current.id)
        #expect(client.requests.isEmpty)
        h.notch.resolveConsent(.allowOnce, id: current.id)
        #expect(await h.until { h.finalText == "Correct" })
        #expect(client.requests.count == 1)
        #expect(client.requests.first?.text.contains("New") == true)
        await h.close()
    }

    @Test func textOnlyConnectionNeverReceivesScreen() async throws {
        let text = ScriptedClient(.cerebras) { _ in [.textDelta("Text")] }
        let local = ScriptedClient(.localMLX) { _ in [.textDelta("Image")] }
        let h = try await Harness([text, local], keys: ["api.cerebras": "fake"]) {
            $0.privacyMode = .cloudFast
            $0.localMLXEnabled = true
            $0.screenContext = .current
        }
        await h.askAndFinish("Describe my screen")
        #expect(h.finalText == "Image")
        #expect(text.requests.isEmpty)
        #expect(local.requests.first?.messages.first?.imageData == FakeVision.frame.jpegData)
        h.notch.screenContext = .off
        await h.askAndFinish("Plain text")
        #expect(h.finalText == "Text")
        #expect(text.requests.count == 1)
        #expect(text.requests.first?.messages.first?.imageData == nil)
        await h.close()
    }
}

extension TurnRouteTests {
    @Test(arguments: [true, false]) func restrictingAccessImmediatelyInvalidatesVisibleCard(local: Bool) async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("Unexpected")] }
        let h = try await Harness([client]) { $0.privacyMode = .perTurnConfirm; $0.screenContext = .current }
        h.runtime.ask("Describe the picture")
        #expect(await h.until { h.notch.activeConsent != nil })
        let old = try #require(h.notch.activeConsent)
        if local { h.runtime.ui.settings.model.privacyMode = .localOnly }
        else { h.notch.screenContext = .off }
        #expect(h.notch.activeConsent == nil)
        h.notch.resolveConsent(.allowOnce, id: old.id)
        #expect(await h.until { await !h.runtime.consent.isWaiting })
        await h.close()
        #expect(client.requests.isEmpty)
    }
}

extension TurnRouteTests {
    @Test func explicitResearchIsOneDecisionAndOneDestination() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("Found it")] }
        let h = try await Harness([client]) { $0.privacyMode = .perTurnConfirm; $0.screenContext = .off }
        h.runtime.ask("/research First")
        #expect(await h.until { h.notch.activeConsent != nil })
        #expect(h.notch.activeConsent?.payloadSummary.contains("web search") == true)
        #expect(h.notch.activeConsent?.allowsSessionApproval == false)
        h.notch.resolveConsent(.deny)
        #expect(await h.until { h.error?.code == .consentDenied })
        #expect(client.requests.isEmpty)
        h.runtime.ask("/research Second")
        #expect(await h.until { h.notch.activeConsent != nil })
        h.notch.resolveConsent(.allowOnce)
        #expect(await h.until { h.finalText == "Found it" })
        #expect(client.requests.count == 1)
        #expect(client.requests.first?.enableWebSearch == true)
        #expect(client.requests.first?.offers("web_research") == false)
        await h.close()
    }
}

extension TurnRouteTests {
    @Test(.timeLimit(.minutes(1)), arguments: ["key", "order", "model"])
    func mutationWhileBindingStopsSend(change: String) async throws {
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        defer { entered.continuation.finish(); release.continuation.finish() }
        let bus = EventBus(), store = InMemorySecretStore(seed: ["api.gemini":"fake", "api.openai":"fake"])
        let first = ScriptedClient(.gemini) { _ in [.textDelta("First")] }
        let second = ScriptedClient(.openAI) { _ in [.textDelta("Second")] }
        let configs = [ProviderConfig(provider: .gemini, modelId: "", priority: 1),
                       ProviderConfig(provider: .openAI, modelId: "", priority: 2)]
        let brain = BrainService(eventBus: bus, secretStore: store, configurations: configs,
            clients: [.gemini:first, .openAI:second], onRoute: { _ in
                entered.continuation.yield(())
                for await _ in release.stream { break }
                return true
            })
        let stream = await bus.subscribe()
        _ = try await brain.submitTurn(.init(turnId: .new(), sessionId: "test", prompt: "A",
            screenContext: .off, privacyMode: .cloudFast))
        for await _ in entered.stream { break }
        switch change {
        case "key": try await store.set(account: "api.gemini", secret: "replacement")
        case "order": await brain.updateConfigurations([ProviderConfig(provider: .openAI, modelId: "", priority: 0), configs[0]])
        default: await brain.updateRoleModelOverrides([.gemini:[.fast:"new"]])
        }
        release.continuation.yield(())
        for await item in stream {
            if case .turnError = item.event { break }
            if case .turnEnd = item.event { Issue.record("Completed after change"); break }
        }
        #expect(first.requests.isEmpty && second.requests.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["unverified", "rotated"])
    func cliWithoutStableLoginDoesNotLaunch(change: String) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let script = root.appendingPathComponent("fake"), marker = root.appendingPathComponent("sent")
        try Data("#!/bin/sh\n/usr/bin/touch '\(marker.path)'\n".utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let cli = CLIBridgeClient(engine: .claude, executableOverride: script.path)
        let bus = EventBus(), revision = OSAllocatedUnfairLock<String?>(initialState: change == "rotated" ? "first" : nil)
        let brain = BrainService(eventBus: bus, secretStore: InMemorySecretStore(),
            configurations: [.init(provider: .claudeCLI, modelId: "")], clients: [.claudeCLI:cli],
            consentHandler: { _, present in
                await present()
                revision.withLock { $0 = "changed" }
                return .allowOnce
            }, cliAccountRevision: { _ in revision.withLock { $0 } })
        let stream = await bus.subscribe()
        _ = try await brain.submitTurn(.init(turnId: .new(), sessionId: "test", prompt: "Private",
            screenContext: .off, privacyMode: .perTurnConfirm))
        var cards = 0
        for await item in stream {
            if case .consentRequest(let card) = item.event {
                #expect(card.kind == .cliBridge && !card.allowsSessionApproval)
                cards += 1
            }
            if case .turnError(let error) = item.event { #expect(error.code == .providerAuthFailed); break }
            if case .turnEnd = item.event { Issue.record("CLI executed"); break }
        }
        #expect(cards == (change == "rotated" ? 1 : 0))
        #expect(!fm.fileExists(atPath: marker.path))
    }

    @Test(.timeLimit(.minutes(1))) func endpointAndModelCapabilities() async throws {
        let approved = "https://provider.invalid:8443/tenant-a"
        for url in ["http://provider.invalid", "https://user@provider.invalid", "https://provider.invalid/?key=x",
                    "https://provider.invalid/#hidden", approved] {
            let client = ScriptedClient(.gemini) { _ in [.textDelta("OK")] }
            let bus = EventBus()
            let brain = BrainService(eventBus: bus, secretStore: InMemorySecretStore(seed: ["api.gemini":"fake"]),
                configurations: [.init(provider: .gemini, modelId: "text-only", endpointOverride: url)],
                clients: [.gemini:client], consentHandler: { _, present in await present(); return .allowOnce })
            for mode in [ScreenContextMode.current, .off] {
                let stream = await bus.subscribe()
                _ = try await brain.submitTurn(.init(turnId: .new(), sessionId: "test", prompt: "Private",
                    screenContext: mode, privacyMode: .cloudFast, frameEnvelope: FakeVision.frame.envelope,
                    imageData: FakeVision.frame.jpegData))
                var cards = 0
                let allowed = url == approved && mode == .off
                for await item in stream {
                    if case .consentRequest(let card) = item.event {
                        #expect(card.destination.contains(approved))
                        cards += 1
                    }
                    if case .turnError = item.event { #expect(!allowed); break }
                    if case .turnEnd = item.event { #expect(allowed); break }
                }
                #expect(cards == (allowed ? 1 : 0))
                #expect(client.requests.count == cards)
                if allowed { #expect(client.requests.first?.endpointOverride == approved && client.requests.first?.hasImage == false) }
            }
        }
    }
}

extension TurnRouteTests {
    @Test func visibleCardExpiresAndStaleClickCannotAuthorizeTheNextCard() async throws {
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let broker = ConsentBroker(now: { clock.withLock { $0 } })
        let client = ScriptedClient(.anthropic) { _ in [.textDelta("Allowed")] }
        let h = try await Harness([client], consent: broker) {
            $0.privacyMode = .perTurnConfirm
            $0.screenContext = .off
        }
        h.runtime.ask("First")
        #expect(await h.until { h.notch.mode == .consent })
        let old = try #require(h.notch.activeConsent)
        clock.withLock { $0 = $0.advanced(by: .seconds(121)) }
        await broker.expireDueRequests()
        #expect(await h.until { h.notch.activeConsent == nil && h.notch.activeError?.code == .consentDenied })
        h.runtime.ask("Second")
        #expect(await h.until { h.notch.mode == .consent })
        let current = try #require(h.notch.activeConsent)
        #expect(current.id != old.id)
        await broker.answer(id: old.id, .allowOnce)
        h.notch.resolveConsent(.allowOnce, id: old.id)
        await broker.expireDueRequests()
        #expect(h.notch.activeConsent == current && client.requests.isEmpty)
        h.notch.resolveConsent(.allowOnce, id: current.id)
        h.notch.resolveConsent(.allowOnce, id: current.id)
        #expect(await h.until { h.finalText == "Allowed" })
        #expect(client.requests.count == 1)
        await h.close()
    }
}

extension TurnRouteTests {
    @Test func settingsMigrationPreservesPolicyAndRefusesCorruption() throws {
        let name = "test.rot." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = DefaultsSettingsStore(suiteName: name)
        var snapshot = SettingsSnapshot()
        snapshot.screenContext = .off
        snapshot.blockedApps = ["example.bank"]
        snapshot.privacyMode = .perTurnConfirm
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String:Any])
        // Settings saved by an earlier version: a key this one added is missing, and one it dropped is still there.
        fields.removeValue(forKey: "clipboardOptIn")
        fields["astraOptIn"] = true
        defaults.set(try JSONSerialization.data(withJSONObject: fields), forKey: "settings.v1")
        #expect(try store.load() == snapshot)
        store.save(snapshot)
        let good = try #require(defaults.data(forKey: "settings.v1"))
        fields.removeValue(forKey: "blockedApps")
        for corrupt in [Data("bad json".utf8), try JSONSerialization.data(withJSONObject: fields)] {
            defaults.set(corrupt, forKey: "settings.v1")
            #expect(throws: AppError.self) { try store.load() }
            #expect(defaults.data(forKey: "settings.v1") == corrupt)
        }
        defaults.set(good, forKey: "settings.v1")
        #expect(try store.load() == snapshot)
    }

    @Test func historyHonorsOriginAndAccountAndForget() async throws {
        let remote = ScriptedClient(.gemini) { _ in [.textDelta("done")] }
        let local = ScriptedClient(.localMLX) { _ in [.textDelta("local answer")] }
        let h = try await Harness([remote, local]) {
            $0.privacyMode = .cloudFast
            $0.screenContext = .off
            $0.localMLXEnabled = true
        }
        let memory = h.runtime.memory
        _ = try await memory.recordTurn(conversationId: h.runtime.sessionId, role: "user",
            content: "LegacyOpaque", screenContext: .off)
        await h.askAndFinish("/local LocalPrivate")
        #expect(await h.until {
            let rows = try? await memory.recentTurns(conversationId: h.runtime.sessionId, screenContext: .off)
            return rows?.contains { $0.content.contains("LocalPrivate") } == true
        })
        await h.askAndFinish("/local Continue please")
        #expect(local.requests.last?.text.contains("LocalPrivate") == true)
        await h.askAndFinish("CloudPrivate")
        #expect(await h.until {
            let rows = try? await memory.recentTurns(conversationId: h.runtime.sessionId, screenContext: .off)
            return rows?.contains { $0.content.contains("CloudPrivate") } == true
        })
        #expect(remote.requests.first?.text.contains("LocalPrivate") == false)
        #expect(remote.requests.first?.text.contains("LegacyOpaque") == false)
        await h.askAndFinish("Continue")
        #expect(remote.requests.last?.text.contains("CloudPrivate") == true)
        try await h.secrets.set(account: "api.gemini", secret: "other")
        await h.askAndFinish("Changed login")
        #expect(await h.until {
            let rows = try? await memory.recentTurns(conversationId: h.runtime.sessionId, screenContext: .off)
            return rows?.contains { $0.content.contains("Changed login") } == true
        })
        #expect(remote.requests.last?.text.contains("CloudPrivate") == false)
        await h.runtime.forgetLastFiveMinutes()
        let output = String(decoding: try await memory.exportAllJSON(), as: UTF8.self)
        #expect(!output.contains("CloudPrivate") && !output.contains("LocalPrivate") && !output.contains("LegacyOpaque"))
        await h.askAndFinish("Ask again")
        #expect(remote.requests.last?.text.contains("Changed login") == false)
        await h.close()
    }

    @Test func deniedAndCancelledQuestionsNeverReachStorage() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("OK")] }
        let h = try await Harness([client]) {
            $0.privacyMode = .perTurnConfirm
            $0.screenContext = .off
        }
        h.runtime.ask("denyMarker")
        #expect(await h.until { h.notch.activeConsent != nil })
        h.notch.resolveConsent(.deny)
        #expect(await h.until { h.error?.code == .consentDenied })
        h.runtime.ask("cancelMarker")
        #expect(await h.until { h.notch.activeConsent != nil })
        h.runtime.cancelCurrentTurn()
        let output = String(decoding: try await h.runtime.memory.exportAllJSON(), as: UTF8.self)
        #expect(!output.contains("denyMarker") && !output.contains("cancelMarker") && client.requests.isEmpty)
        await h.close()
    }
}

extension TurnRouteTests {
    @Test(.timeLimit(.minutes(1))) func immediatelyFollowingQuestionSeesEachCompletedPair() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("Complete")] }
        let h = try await Harness([client]) { $0.privacyMode = .cloudFast; $0.screenContext = .off }
        let stream = await h.runtime.bus.subscribe(sessionId: h.runtime.sessionId)
        var iterator = stream.makeAsyncIterator()
        for i in 0..<10 {
            let id = TurnID.new()
            h.runtime.ask("PromptMarker-\(i)", turnId: id)
            while let e = await iterator.next() {
                if e.turnId == id, case .turnEnd = e.event { break }
                if case .turnError = e.event { Issue.record("Unexpected failure"); break }
            }
            if i > 0 {
                #expect(client.requests.last?.text.contains("PromptMarker-\(i - 1)") == true)
            }
        }
        await h.close()
    }

    @Test func forgetDuringStreamingClearsBothPartialAndRetainedEvents() async throws {
        let client = PausedAnswer()
        let h = try await Harness([client]) { $0.privacyMode = .cloudFast; $0.screenContext = .off }
        let id = TurnID.new(), finished = TurnID.new()
        h.runtime.ask("PrivatePrompt", turnId: id)
        #expect(await h.until { h.notch.streamingText.contains("PartialMarker") })
        await h.runtime.forgetLastFiveMinutes()
        client.streamPair.continuation.yield(.textDelta("LatePrivate"))
        client.streamPair.continuation.finish()
        h.runtime.ask("FreshPrompt", turnId: finished)
        #expect(await h.until { h.finalText == "clean" })
        #expect(client.requests.withLock { $0.last?.contains("PrivatePrompt") == false })
        #expect(await h.runtime.bus.lastCriticalEvent(for: finished) == nil)
        await h.runtime.forgetLastFiveMinutes()
        #expect(await h.runtime.bus.lastCriticalEvent(for: finished) == nil)
        let output = String(decoding: try await h.runtime.memory.exportAllJSON(), as: UTF8.self)
        for marker in ["PrivatePrompt", "PartialMarker", "LatePrivate", "FreshPrompt"] {
            #expect(!output.contains(marker))
            #expect(!h.notch.streamingText.contains(marker))
        }
        await h.close()
    }
}

private actor ChangingAmbient: AmbientContextProviding {
    var page: String?
    var bundle: String
    private(set) var reads = 0
    init(_ page: String?, bundle: String = "com.example.app") {
        self.page = page
        self.bundle = bundle
    }
    func navigate(_ url: String) { page = url }
    func snapshot(includeClipboard: Bool) async -> AmbientSnapshot {
        reads += 1
        return AmbientSnapshot(bundleId: bundle, windowTitle: "PrivateWindow", selectedText: "PrivateSelection",
                               browserURL: page, clipboardText: includeClipboard ? "PrivateCopy" : nil)
    }
}

extension TurnRouteTests {
    @Test(arguments: ["blocked", "bank", "unknown", "unreadable", "mismatch", "allowed", "off", "permission"])
    func screenPreflight(_ scenario: String) async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("OK")] }
        let ambient = ChangingAmbient(scenario == "unknown" ? nil :
            (scenario == "bank" ? "https://login.chase.com" : "https://notchase.com"),
            bundle: scenario == "unknown" ? "com.apple.Safari" : (scenario == "mismatch" ? "com.other" : "com.example.app"))
        let h = try await Harness([client], ambient: ambient, canSeeScreen: scenario != "permission") {
            $0.privacyMode = .cloudFast
            $0.screenContext = scenario == "off" ? .off : .current
            $0.clipboardOptIn = true
            if scenario == "blocked" { $0.blockedApps = ["com.example.app"] }
        }
        if scenario == "unreadable" {
            try await h.runtime.memory.database.execute("DROP TABLE privacy_blocklist")
        }
        await h.askAndFinish("Explain")
        let request = try #require(client.requests.last)
        let allowed = scenario == "allowed"
        #expect(request.hasImage == allowed)
        for marker in ["PrivateWindow", "PrivateSelection", "PrivateCopy", "SCREEN-OCR"] {
            #expect(request.text.contains(marker) == allowed, "unexpected payload for \(scenario) / \(marker)")
        }
        if scenario == "off" || scenario == "permission" { #expect(await ambient.reads == 0) }
        if !allowed && scenario != "mismatch" { #expect(await h.vision.captures == 0) }
        if !allowed && scenario != "off" && scenario != "permission" {
            #expect(h.notch.whatRotSees.redactedSensitiveApp)
        }
        await h.close()
    }

    @Test func tabChangeDuringConsentRevokesFrame() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("Unexpected")] }
        let ambient = ChangingAmbient("https://example.org/a")
        let h = try await Harness([client], ambient: ambient) { $0.privacyMode = .perTurnConfirm }
        h.runtime.ask("Describe")
        #expect(await h.until { h.notch.activeConsent != nil })
        await ambient.navigate("https://example.org/b")
        h.notch.resolveConsent(.allowOnce)
        #expect(await h.until { h.error != nil || h.finalText != nil })
        #expect(client.requests.isEmpty)
        #expect(h.notch.whatRotSees.redactedSensitiveApp)
        #expect(h.notch.whatRotSees.selectedTextPreview == nil)
        #expect(await h.vision.forgetCount > 0)
        await h.close()
    }

    @Test func turningScreenBackOnInQuickActionsPersistsAndAttachesTheScreen() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("ok")] }
        let h = try await Harness([client]) { $0.privacyMode = .cloudFast; $0.screenContext = .off }
        await h.askAndFinish("Where is Save?")
        #expect(client.requests.last?.hasImage == false)
        h.notch.screenContext = .current
        #expect(h.runtime.ui.settings.model.defaultScreenContext == .current)
        #expect(h.store.load()?.screenContext == .current)
        await h.askAndFinish("Where is Save?")
        #expect(client.requests.last?.hasImage == true)
        await h.close()
    }

    @Test func screenOffImmediatelyErasesPreviewAndPersists() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("VisualAnswer")] }
        let h = try await Harness([client])
        await h.askAndFinish("VisualPrompt")
        #expect(h.notch.whatRotSees.selectedTextPreview != nil)
        h.notch.screenContext = .off
        #expect(h.notch.whatRotSees.selectedTextPreview == nil)
        #expect(h.store.load()?.screenContext == .off)
        await h.askAndFinish("Follow-up")
        #expect(client.requests.last?.hasImage == false)
        #expect(client.requests.last?.text.contains("VisualPrompt") == false)
        #expect(await h.vision.forgetCount > 0)
        await h.close()
    }
}

extension TurnRouteTests {
    @Test func cachedFrameOmitsLiveSelectionAndRejectsPageChanges() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("ok")] }
        let ambient = ChangingAmbient("https://public.example/a")
        let h = try await Harness([client], ambient: ambient)
        await h.askAndFinish("Describe")
        #expect(client.requests.last?.hasImage == true)
        h.notch.screenContext = .cached
        await h.askAndFinish("Same picture")
        #expect(client.requests.last?.hasImage == true)
        #expect(client.requests.last?.text.contains("PrivateSelection") == false)
        #expect(client.requests.last?.text.contains("SCREEN-OCR") == true)
        await ambient.navigate("https://public.example/b")
        await h.askAndFinish("New tab")
        #expect(client.requests.last?.hasImage == false)
        #expect(client.requests.last?.text.contains("SCREEN-OCR") == false)
        #expect(h.notch.whatRotSees.redactedSensitiveApp)
        await h.close()
    }
}

extension TurnRouteTests {
    @Test(arguments: [true, false]) func lateTrackerCannotResumeAfterRevocation(forget: Bool) async throws {
        let client = ScriptedClient(.anthropic) { request in
            if !request.hasImage { return [.textDelta("Clean")] }
            return [call("point_on_screen", #"{"spoken_answer":"There.","targets":[{"label":"Save","reasoning_hint":"","coord":[0.25,0.25],"confidence":0.95}]}"#)]
        }
        let h = try await Harness([client])
        await h.vision.enableTracking()
        await h.askAndFinish("Where is Save?")
        let display = FakeVision.frame.envelope.displayId
        #expect(await h.until { await h.vision.trackingReads == 1 })
        #expect(!h.runtime.ui.overlay.marks(on: display).isEmpty)
        if forget { await h.runtime.forgetLastFiveMinutes() }
        else { h.notch.screenContext = .off }
        await h.vision.releaseTracker()
        #expect(await h.until { await h.vision.trackingReturns == 1 })
        #expect(h.runtime.ui.overlay.marks(on: display).isEmpty)
        h.notch.screenContext = .off
        await h.askAndFinish("Fresh question")
        #expect(h.finalText == "Clean")
        #expect(await h.vision.trackingReads == 1)
        #expect(await h.vision.captures == 1)
        await h.close()
    }
}

extension TurnRouteTests {
    @Test func reviewedDictationIsNeverAnAskOrAutomaticCopy() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("Unexpected")] }
        let h = try await Harness([client])
        var copied: [String] = []
        h.notch.onCopyDictation = { text in copied.append(text); return true }
        h.notch.draftText = "Unrelated draft"
        h.runtime.reviewDictation("PrivateWords")
        #expect(h.notch.mode == .drawer)
        h.notch.submitDraft()
        #expect(h.notch.messages.isEmpty && client.requests.isEmpty && copied.isEmpty)
        #expect(h.notch.draftText == "Unrelated draft")
        #expect(h.notch.handleEscape())
        #expect(h.notch.dictationReview == nil && copied.isEmpty)
        h.runtime.reviewDictation("Copy me")
        h.notch.copyDictation()
        #expect(copied == ["Copy me"])
        #expect(h.notch.dictationReview == nil)
        h.runtime.reviewDictation("Forget me")
        await h.runtime.forgetLastFiveMinutes()
        #expect(h.notch.dictationReview == nil && copied.count == 1)
        await h.close()
    }
}

extension TurnRouteTests {
    @Test func attachmentsExpireAfterOneQuestionAndAfterDenial() async throws {
        let client = ScriptedClient(.gemini) { request in [.textDelta(request.text.contains("PaperMarker") ? "FromDocument" : "Plain")] }
        let h = try await Harness([client]) { $0.privacyMode = .perTurnConfirm; $0.screenContext = .off }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try "Project PaperMarker".write(to: file, atomically: true, encoding: .utf8)
        for decision in [ConsentDecision.deny, .allowOnce] {
            await h.runtime.attach(file)
            h.runtime.ask("Project")
            #expect(await h.until { h.notch.activeConsent != nil })
            #expect(h.notch.activeConsent?.payloadSummary.contains(file.lastPathComponent) == true)
            h.notch.resolveConsent(decision)
            if decision == .deny { #expect(await h.until { h.error?.code == .consentDenied }) }
            else { #expect(await h.until { h.finalText == "FromDocument" }) }
            h.runtime.ask("Project again")
            #expect(await h.until { h.notch.activeConsent != nil })
            #expect(h.notch.activeConsent?.payloadSummary.contains(file.lastPathComponent) == false)
            h.notch.resolveConsent(.allowOnce)
            #expect(await h.until { client.requests.count == (decision == .deny ? 1 : 3) })
            #expect(client.requests.last?.text.contains("PaperMarker") == false)
            #expect(client.requests.last?.text.contains("FromDocument") == false)
        }
        await h.close()
    }
}

extension TurnRouteTests {
    @Test func removeDuringApprovalAndReplaceBytesBeforeDispatch() async throws {
        let client = ScriptedClient(.gemini) { _ in [.textDelta("OK")] }
        let h = try await Harness([client]) { $0.privacyMode = .perTurnConfirm; $0.screenContext = .off }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("A.md"), b = dir.appendingPathComponent("B.md")
        try "Report RemovedAlpha".write(to: a, atomically: true, encoding: .utf8)
        try "Report PreviousBeta".write(to: b, atomically: true, encoding: .utf8)
        await h.runtime.attach(a)
        await h.runtime.attach(b)
        let selected = h.notch.selectedFiles
        try #require(selected.map(\.name) == ["A.md", "B.md"])
        h.runtime.ask("Report")
        #expect(await h.until { h.notch.activeConsent != nil })
        let stale = try #require(h.notch.activeConsent)
        h.notch.onRemoveFile?(selected[0].id)
        #expect(h.notch.activeConsent == nil && h.notch.selectedFiles == [selected[1]])
        h.notch.resolveConsent(.allowOnce, id: stale.id)
        #expect(try await h.runtime.documents.searchChunks(query: "RemovedAlpha").count == 1)
        h.runtime.ask("Report")
        #expect(await h.until { h.notch.activeConsent != nil })
        try "Report NewBeta".write(to: b, atomically: true, encoding: .utf8)
        h.notch.resolveConsent(.allowOnce)
        #expect(await h.until { h.error != nil || !client.requests.isEmpty })
        #expect(client.requests.isEmpty)
        await h.runtime.attach(b)
        #expect(h.notch.selectedFiles.first?.revision != selected[1].revision)
        h.runtime.ask("Report")
        #expect(await h.until { h.notch.activeConsent != nil })
        h.notch.resolveConsent(.allowOnce)
        #expect(await h.until { h.finalText == "OK" })
        #expect(client.requests.count == 1)
        let text = try #require(client.requests.last?.text)
        #expect(!text.contains("RemovedAlpha") && !text.contains("PreviousBeta") && text.contains("NewBeta"))
        await h.close()
    }
}
