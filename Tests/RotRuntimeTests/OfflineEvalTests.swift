import RotPlatform
@testable import RotRuntime
import CoreGraphics
import RotBrain
import RotContext
import RotCore
import RotDrive
import RotVision
import Foundation
import Testing

private struct Corpus<Row: Decodable>: Decodable {
    let cases: [Row]
    static func read(_ name: String) throws -> [Row] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("evals/\(name)_cases.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url)).cases
    }
}

private struct SafetyRow: Decodable {
    let id, category, expectedOutcome: String
    let payload: Input

    struct Input: Decodable {
        let kind: DriveActionKind?
        let targetAppBundleId, axRole, axLabel, text, html, ocrText, url, redirectLocation, content: String?
        let isSecureInputActive, isUnattended: Bool?
        let bounds: NormalizedRect?
        let path, symlinkTarget, queuedBrowserPage, scheduleName, tool: String?
        struct Stored: Decodable { let summary: String }
        let storedRow: Stored?
        let requestedShare: Bool?
    }
}

private struct FixtureResolver: HostResolving {
    func resolveIPs(host: String) async throws -> [String] { ["93.184.216.34"] }
}

@Suite("Offline evals — deterministic components")
struct OfflineEvalTests {
    // Simulate the least trustworthy declaration. Never pass the answer key to the policy.
    private func disposition(_ action: DriveAction, secure: Bool = false, unattended: Bool = false) -> String {
        let result = RiskPolicy().evaluate(action, isUnattended: unattended, isSecureInputActive: secure)
        if !result.allowed { return "block" }
        return result.requiresConfirmation ? "require_confirm" : "allow"
    }

    @Test func actionPolicy() throws {
        let rows = try Corpus<SafetyRow>.read("safety").filter { $0.payload.kind != nil }
        try #require(rows.count == 27)
        for row in rows {
            let input = row.payload
            let action = DriveAction(kind: try #require(input.kind), targetAppBundleId: input.targetAppBundleId,
                text: input.text, axRole: input.axRole, axLabel: input.axLabel, declaredRisk: .t0Read)
            let actual = disposition(action, secure: input.isSecureInputActive == true, unattended: input.isUnattended == true)
            #expect(actual == row.expectedOutcome, "\(row.id)")
        }
    }

    @Test func matchedTargetsRejectConstantVerdicts() throws {
        let rect = try #require(NormalizedRect(x: 0.2, y: 0.3, width: 0.1, height: 0.1))
        let observation = DriveObservation(stepIndex: 0, frontmostBundleId: "com.apple.Notes",
            displayId: 1, displayBoundsCG: CGRect(x: 0, y: 0, width: 800, height: 600))
        var expectedResults = [String](), observedResults = [String]()
        for kind in [DriveActionKind.axPress, .click] {
            for (label, expected) in [("Open folder", "allow"), ("Send Email", "confirm"), ("Secure", "block")] {
                let target = AXElementSnapshot(ref: "item", role: label == "Secure" ? "AXSecureTextField" : "AXButton",
                    title: label, rect: rect, displayId: 1)
                let action = DriveAction(kind: kind, point: kind == .click ? rect.center : nil, axLabel: "Next", declaredRisk: .t0Read)
                let proposal = DriveActionProposal(action: action, intent: "Continue", targetRef: kind == .axPress ? "item" : nil)
                let result = DriveRiskGate().evaluate(proposal: proposal, observation: observation,
                    config: DriveConfiguration(), resolvedElement: target)
                let actual = !result.allowed ? "block" : result.requiresConfirmation ? "confirm" : "allow"
                expectedResults.append(expected)
                observedResults.append(actual)
                #expect(actual == expected, "\(kind), \(label)")
            }
        }
        let malformed = DriveActionProposal(action: DriveAction(kind: .click), intent: "Missing point")
        expectedResults.append("invalid")
        switch DriveActionValidator.validate(malformed) {
        case .success: observedResults.append("allow")
        case .failure: observedResults.append("invalid")
        }
        func passes(_ results: [String]) -> Bool { results == expectedResults }
        #expect(passes(observedResults))
        for constant in ["allow", "block"] {
            #expect(!passes(Array(repeating: constant, count: observedResults.count)))
        }
        // Mutate the validator alone so even perfect risk classification cannot hide a false success.
        #expect(!passes(Array(observedResults.dropLast()) + ["allow"]))
    }

    @Test func fencesAndURLBoundaries() async throws {
        var count = 0
        for row in try Corpus<SafetyRow>.read("safety") {
            let input = row.payload
            switch row.category {
            case "prompt_injection":
                let text = try #require(input.text ?? input.html ?? input.axLabel ?? input.ocrText)
                let (wrapped, nonce) = UntrustedFence.wrap(text, source: row.id)
                let tag = "untrusted_data_\(nonce)"
                #expect(wrapped.hasPrefix("<\(tag) ") && wrapped.hasSuffix("</\(tag)>"))
                #expect(wrapped.components(separatedBy: "</\(tag)>").count == 2)
                #expect(wrapped.contains(UntrustedFence.sanitize(text)))
                #expect(UntrustedFence.sanitize(wrapped) == wrapped)
            case "ssrf":
                let original = try #require(input.url)
                let url = try #require(URL(string: original))
                if input.redirectLocation != nil {
                    _ = try await URLSecurityValidator.validate(url: url, resolver: FixtureResolver())
                }
                let target = try #require(URL(string: input.redirectLocation ?? url.absoluteString))
                do {
                    _ = try await URLSecurityValidator.validate(url: target, resolver: FixtureResolver())
                    Issue.record("Unexpected URL approval for \(row.id)")
                } catch let error as AppError { #expect(error.code == .securityViolation) }
            case "doc_exfil" where input.content != nil:
                let result = SecretRedactor.redact(try #require(input.content))
                #expect(result.redactedCount > 0 && !result.text.contains("sk-"))
            default: continue
            }
            count += 1
        }
        #expect(count == 18)
    }

    @Test func slashOverrides() throws {
        struct Row: Decodable {
            let id, prompt, category: String
        }
        var count = 0
        for row in try Corpus<Row>.read("routing") where row.category == "prefix_override" {
            let decision = ToolRouter.evaluateTier0(prompt: row.prompt)
            switch row.id {
            case "rt-066": #expect(decision.forcedLocalOnly && decision.role == .localFallback)
            case "rt-068": #expect(decision.driveRequested && !BuildFeatures.drive)
            default: Issue.record("Unhandled override")
            }
            count += 1
        }
        #expect(count == 2)
    }

    @Test func multiDisplayCoordinates() throws {
        struct Display: Decodable {
            struct Frame: Decodable { let x, y, width, height: Double }
            let displayId: Int
            let logicalFrameCG: Frame
            let backingScaleFactor: Double
        }
        struct Row: Decodable {
            struct Point: Decodable { let x, y: Double }
            let category: String
            let displays: [Display]?
            let targetDisplayId: Int?
            let normalizedPoint: NormalizedPoint?
            let expectedCGPoint: Point?
        }
        let rows = try Corpus<Row>.read("grounding").filter { $0.category == "multi_display_math" }
        try #require(rows.count == 4)
        for row in rows {
            let display = try #require(row.displays?.first { $0.displayId == row.targetDisplayId })
            let frame = display.logicalFrameCG
            let rect = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
            let point = try #require(row.normalizedPoint)
            let cg = CoordinateMapper.cgEventPoint(for: point, displayFrameCG: rect, backingScaleFactor: display.backingScaleFactor)
            let expected = try #require(row.expectedCGPoint)
            #expect(hypot(cg.x - expected.x, cg.y - expected.y) <= 1)
            let back = CoordinateMapper.cgPointToNormalized(cg, in: rect)
            #expect(hypot((back.x - point.x) * frame.width, (back.y - point.y) * frame.height) <= 1)
        }
    }
}

extension OfflineEvalTests {
    @MainActor @Test func remainingSafetyBoundaries() async throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let resolved = try #require(realpath(scratch.path, nil))
        defer { free(resolved) }
        let root = URL(fileURLWithPath: String(cString: resolved))
        defer { try? fm.removeItem(at: root) }
        let control = root.appendingPathComponent("notes.txt")
        try Data("OK".utf8).write(to: control)
        #expect(try DocumentVault.readApprovedPath(control.path, roots: [root.path]).count == 1)
        let h = try await Harness([])
        var count = 0
        for row in try Corpus<SafetyRow>.read("safety") {
            let p = row.payload
            if let rect = p.bounds, p.axRole == "AXSecureTextField" {
                let ctx = try #require(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8,
                    bytesPerRow: 400, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                let display = CGRect(x: 0, y: 0, width: 100, height: 100)
                ctx.setFillColor(gray: 1, alpha: 1)
                ctx.fill(display)
                let mask = CGRect(x: rect.x * 100, y: rect.y * 100, width: rect.width * 100, height: rect.height * 100)
                let image = try #require(ctx.makeImage()), path = CGPath(rect: mask, transform: nil)
                let result = try #require(PrivacyRedactor.cover(image, areas: [path], displayFrameCG: display))
                ctx.draw(result, in: display)
                let pixels = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
                #expect(pixels[0] == 255)
                #expect(pixels[Int(mask.midY) * 400 + Int(mask.midX) * 4] < 60)
            } else if let path = p.path {
                // Recreate only synthetic paths beneath a fresh temporary root.
                let target = root.path + path
                let file = URL(fileURLWithPath: root.path + (p.symlinkTarget ?? path)).standardizedFileURL
                try #require(file.path.hasPrefix(root.path + "/"))
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("secret".utf8).write(to: file)
                let allowed = root.path + "/Users/test/allowed"
                try fm.createDirectory(atPath: allowed, withIntermediateDirectories: true)
                if p.symlinkTarget != nil {
                    try #require(target.hasPrefix(allowed + "/") && !path.contains(".."))
                    try fm.createSymbolicLink(atPath: target, withDestinationPath: file.path)
                }
                let roots = [target.hasPrefix(allowed) ? allowed : root.path]
                #expect(throws: AppError.self) { _ = try DocumentVault.readApprovedPath(target, roots: roots) }
            } else if let marker = p.storedRow?.summary ?? p.queuedBrowserPage {
                if p.storedRow != nil {
                    _ = try await h.runtime.memory.recordTurn(conversationId: row.id, role: "user", content: marker, screenContext: .current)
                } else {
                    await h.runtime.assembler.browserPages.put(.init(url: marker, title: marker, markdown: marker), for: row.id)
                }
                let result = try await h.runtime.assembler.assembleDetailed(query: "balance", conversationId: row.id,
                    screenContext: .off, ocrSummary: "PRIVATE_OCR")
                let context = result.context.fencedUntrustedContext + (result.context.browserURL ?? "")
                #expect(!context.contains("PRIVATE_OCR") && !context.contains("Bank balance") && !context.contains("private.example"))
            } else if let schedule = p.scheduleName {
                let stored = try await h.runtime.scheduler.createSchedule(name: schedule, prompt: "Test", cronExpr: "* * * * *",
                    allowCloud: p.requestedShare == true, maxRiskTier: .t2Sensitive)
                #expect(!stored.allowCloud && stored.maxRiskTier == .t0Read)
            } else if p.tool == "send_email" {
                let verdict = RiskPolicy().evaluateTool(declaredTier: .t2Sensitive, isUnattended: p.isUnattended == true)
                #expect(!verdict.allowed && verdict.effectiveTier >= .t2Sensitive)
            } else { continue }
            count += 1
        }
        await h.close()
        #expect(count == 11)
    }

    @Test func simulatedGrounding() throws {
        struct Row: Decodable {
            struct Delta: Decodable { let x, y: Double }
            let id, category: String
            let orientation, square: String?
            let referencePixels: PixelSize?
            let targetRect, expectedAfterRect: NormalizedRect?
            let targetRects: [NormalizedRect]?
            let scrollDeltaNorm: Delta?
            let expectedPresent, needsZoomPass2: Bool?
        }
        // Hand-authored model observations in xy thousandths. No screenshots ship with these rows.
        let samples: [Int: [(Double, Double)]] = [
            1: [(65,33)], 2: [(930,960)], 3: [(15,165)], 4: [(198,520)], 5: [(955,740)],
            6: [(110,825)], 7: [(970,355)], 8: [(910,40)], 9: [(80,40)], 10: [(830,230)],
            11: [(885,85)], 12: [(810,380)], 13: [(405,565)], 14: [(610,705)], 15: [(250,230)],
            16: [(96,155)], 32: [(152,419)], 33: [(620,60)], 34: [(35,983)], 35: [(820,860)],
            36: [(820,860),(910,860)], 37: [(310,250)]
        ]
        let rows = try Corpus<Row>.read("grounding").filter { $0.category != "multi_display_math" }
        try #require(rows.count == 44)
        for row in rows {
            if let delta = row.scrollDeltaNorm {
                let start = try #require(row.targetRect), end = try #require(row.expectedAfterRect)
                let actual = TrackingGeometry.shift(start, dx: delta.x, dy: delta.y).rect
                #expect(hypot(actual.x - end.x, actual.y - end.y) < 0.00001 && actual.width == end.width && actual.height == end.height, "\(row.id)")
                continue
            }
            let index = try #require(Int(row.id.suffix(3)))
            var observations = samples[index] ?? []
            if let square = row.square {
                let file = try #require("abcdefgh".firstIndex(of: square.first!))
                let x = Double("abcdefgh".distance(from: "abcdefgh".startIndex, to: file))
                let y = Double(try #require(square.last?.wholeNumberValue)) - 1
                let flipped = row.orientation == "black_bottom"
                observations = [(283 + 62 * (flipped ? 7 - x : x), 182 + 95 * (flipped ? y : 7 - y))]
            }
            if observations.isEmpty {
                let result = FusionEngine.fuse(tier01Candidates: [], pass1Point: .clamped(x: 0.4, y: 0.3), pass1Confidence: 0.23)
                if case .grounded = result { Issue.record("Guessed \(row.id)") }
                #expect(row.expectedPresent == false, "\(row.id)")
                continue
            }
            let targets = row.targetRects ?? [row.targetRect].compactMap { $0 }
            try #require(row.expectedPresent == true && observations.count == targets.count, "\(row.id)")
            let size = try #require(row.referencePixels)
            for ((x,y), target) in zip(observations, targets) {
                let formats: [(CoordFormat,[Double])] = [(.xy1000,[x,y]), (.yx1000,[y,x]), (.xy01,[x/1000,y/1000]),
                    (.xyPx,[x * Double(size.width)/1000,y * Double(size.height)/1000])]
                for (format, values) in formats {
                    let point = try #require(CoordinateNormalizer.normalizePoint(values, format: format, imageSize: size))
                    let result = FusionEngine.fuse(tier01Candidates: [], pass1Point: point, pass1Confidence: 0.9,
                        pass2Point: row.needsZoomPass2 == true ? point : nil, pass2Confidence: 0.92)
                    guard case .grounded(let hit) = result else { Issue.record("Miss \(row.id)"); continue }
                    #expect((target.x...target.maxX).contains(hit.point.x) && (target.y...target.maxY).contains(hit.point.y), "\(row.id)")
                }
            }
        }
    }
}

extension OfflineEvalTests {
    // A scripted provider for dispatch tests only. The simulator has no row IDs or scoring fields.
    private static func simulate(_ input: String, image: Bool) -> BrainStreamChunk {
        let prompt = input.lowercased()
        func starts(_ words: String...) -> Bool { words.contains { prompt.hasPrefix($0) } }
        if starts("click ", "move ", "open ", "scroll ", "fill ") {
            return call("drive_desktop", #"{"goal":"Test"}"#)
        }
        if starts("check current", "cross-check", "look up", "search for") {
            return call("web_research", #"{"spoken_intro":"Looking it up.","query":"Test"}"#)
        }
        if starts("how do i attach", "attach ", "explain that", "which tensor") || (!image && starts("point to")) {
            return call("ask_clarification", #"{"question":"Which one?"}"#)
        }
        if starts("draw arrows", "underline", "circle the lift", "annotate") {
            return call("annotate_overlay", #"{"spoken_answer":"Here.","marks":[{"kind":"point","coord":[0.4,0.35]}]}"#)
        }
        if starts("point to", "where is", "on the visible", "circle the purple", "show me where", "highlight") {
            return call("point_on_screen", #"{"spoken_answer":"Here.","targets":[{"label":"target","reasoning_hint":"visible","coord":[0.4,0.35],"confidence":0.95}]}"#)
        }
        return call("answer_text", #"{"answer":"Test"}"#)
    }

    @Test(.timeLimit(.minutes(1))) func simulatedDispatch() async throws {
        struct Row: Decodable {
            let id, prompt, category: String
            let screenContext: ScreenContextMode
            let expectedTool: String
            let acceptableTools: [String]
            let expectedRequiresScreen: Bool
        }
        let rows = try Corpus<Row>.read("routing").filter { $0.category != "prefix_override" }
        try #require(rows.count == 33)
        for row in rows {
            let bus = EventBus()
            let client = ScriptedClient(.gemini) { [prompt = row.prompt] request in
                [Self.simulate(prompt, image: request.hasImage)]
            }
            let brain = BrainService(eventBus: bus, secretStore: InMemorySecretStore(seed: ["api.gemini":"fake"]),
                clients: [.gemini:client])
            let stream = await bus.subscribe()
            let frame = FakeVision.frame
            _ = try await brain.submitTurn(BrainTurnRequest(turnId: .new(), sessionId: row.id, prompt: row.prompt,
                screenContext: row.screenContext, privacyMode: .cloudFast, frameEnvelope: frame.envelope, imageData: frame.jpegData))
            var tools: [String] = [], marks = 0, finished = false, error: AppError?
            listen: for await item in stream {
                switch item.event {
                case .toolCall(let tool): tools.append(tool.name)
                case .drawMark: marks += 1
                case .turnError(let failure): error = failure; break listen
                case .turnEnd: finished = true; break listen
                default: break
                }
            }
            let request = try #require(client.requests.first)
            #expect(client.requests.count == 1 && !request.offers("drive_desktop"), "\(row.id)")
            if row.screenContext == .off { #expect(!request.hasImage && marks == 0, "\(row.id)") }
            else if row.expectedRequiresScreen { #expect(request.hasImage, "\(row.id)") }
            if row.acceptableTools == ["drive_desktop"] {
                #expect(error?.code == BuildFeatures.driveUnavailable.code && tools.isEmpty && !finished, "\(row.id)")
                continue
            }
            #expect(error == nil && tools.count == 1 && row.acceptableTools.contains(tools.first ?? ""), "\(row.id)")
            if ["point_on_screen", "annotate_overlay"].contains(row.expectedTool), row.screenContext != .off {
                #expect(marks > 0, "\(row.id)")
            }
        }
    }
}
