import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import Testing
import RotCore
@testable import RotVision

@Suite("OCR, SoM/Ruler Annotator & 4-Tier AnchorTracker")
struct OCROverlayAndTrackerTests {
    private func renderSyntheticTextImage(text: String, size: CGSize = CGSize(width: 600, height: 180)) -> CGImage {
        let w = Int(size.width)
        let h = Int(size.height)
        let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(origin: .zero, size: size))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 42, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: CGColor(red: 0.08, green: 0.1, blue: 0.14, alpha: 1)]
        ))
        ctx.textPosition = CGPoint(x: 40, y: 70)
        CTLineDraw(line, ctx)
        return ctx.makeImage()!
    }

    private func makeShiftedGrayBuffer(width: Int = 320, height: Int = 200, shiftX: Int, shiftY: Int) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_OneComponent8,
            nil,
            &pb
        )
        let buf = pb!
        #expect(status == kCVReturnSuccess)
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        for y in 0..<height {
            for x in 0..<width {
                // Non-repeating asymmetric L-shaped high-contrast pattern so registration is unique in 2D.
                let lx = x - shiftX
                let ly = y - shiftY
                let inVert = (lx >= 110 && lx < 132 && ly >= 60 && ly < 140)
                let inHoriz = (lx >= 110 && lx < 185 && ly >= 118 && ly < 140)
                let inDot = (lx >= 155 && lx < 172 && ly >= 72 && ly < 89)
                base[y * bpr + x] = (inVert || inHoriz || inDot) ? 20 : 235
            }
        }
        return buf
    }

    @Test func visionOCREngineRecognizesSyntheticText() async throws {
        let engine = VisionOCREngine(defaultTimeoutSeconds: 45.0)
        let image = renderSyntheticTextImage(text: "Export Report")
        let tokens = try await engine.recognize(in: image, isROICrop: true, timeoutSeconds: 45.0)
        #expect(tokens.contains { $0.text.lowercased().contains("export") })
        #expect(await engine.warmupState == .idle)
    }

    @Test func exhaustedOCRBudgetFailsBeforeRecognition() async throws {
        let engine = VisionOCREngine()
        let image = renderSyntheticTextImage(text: "Export Report")
        do {
            _ = try await engine.recognize(in: image, timeoutSeconds: 0)
            Issue.record("An expired request returned OCR results")
        } catch let error as AppError {
            #expect(error.code == .timeout)
            #expect(error.retryable)
        }
    }

    @Test func overlayAnnotatorSoMAndRulerBorder() {
        let img = renderSyntheticTextImage(text: "Save   Cancel")
        let cands = [
            GroundCandidate(label: "Save", point: NormalizedPoint(x: 0.25, y: 0.5)!, rect: NormalizedRect(x: 0.10, y: 0.35, width: 0.20, height: 0.25)!, confidence: 0.95, source: "accessibility"),
            GroundCandidate(label: "Cancel", point: NormalizedPoint(x: 0.65, y: 0.5)!, rect: NormalizedRect(x: 0.50, y: 0.35, width: 0.20, height: 0.25)!, confidence: 0.95, source: "vision")
        ]
        let som = OverlayAnnotator.renderSetOfMark(image: img, candidates: cands)
        #expect(som != nil)
        #expect(som!.lookup.count == 2)
        #expect(som!.lookup[1]?.label == "Save")
        #expect(som!.lookup[2]?.label == "Cancel")

        let sourceRect = NormalizedRect(x: 0.20, y: 0.25, width: 0.40, height: 0.50)!
        let cropped = OverlayAnnotator.cropROI(from: img, rect: sourceRect, maxLongEdge: 1568)!
        let ruled = OverlayAnnotator.renderRulerBorder(image: cropped, sourceRect: sourceRect, marginFraction: 0.06)!
        #expect(ruled.image.width > cropped.width)
        #expect(ruled.image.height > cropped.height)
        #expect(ruled.descriptor.marginX > 0.03 && ruled.descriptor.marginX < 0.12)

        // Center of ruler-bordered image must invert back to sourceRect.center.
        let centerBack = CoordinateMapper.roiModelPointToDisplay(first: 500, second: 500, space: .qwen1000, crop: ruled.descriptor)
        #expect(abs(centerBack.x - sourceRect.center.x) < 1e-6)
        #expect(abs(centerBack.y - sourceRect.center.y) < 1e-6)
    }

    @Test func trackerGeometryShiftOffscreenAndInvalidation() {
        let r = NormalizedRect(x: 0.40, y: 0.10, width: 0.10, height: 0.05)!
        let offTop = TrackingGeometry.shift(r, dx: 0, dy: -0.20)
        #expect(offTop.offscreenEdge == .top)
        let offRight = TrackingGeometry.shift(r, dx: 0.65, dy: 0)
        #expect(offRight.offscreenEdge == .right)
        let visible = TrackingGeometry.shift(r, dx: 0.05, dy: 0.05)
        #expect(visible.offscreenEdge == nil)
        #expect(abs(visible.rect.x - 0.45) < 1e-9)

        let mark = DrawMark(turnId: .new(), displayId: 1, kind: .point, anchor: r.center, rect: r)
        var anchor = TrackedAnchor(mark: mark, displayId: 1, windowId: 42, ownerPid: 99, windowTitleHash: 111, windowFrameCG: CGRect(x: 100, y: 100, width: 800, height: 600), initialRect: r)
        // Harmless typing/modifier/click must NOT clear valid marks.
        #expect(TrackingGeometry.reaction(for: .modifierKey, anchor: anchor) == .active)
        #expect(TrackingGeometry.reaction(for: .textTyping, anchor: anchor) == .active)
        #expect(TrackingGeometry.reaction(for: .neutralClick, anchor: anchor) == .active)
        // Title change / Escape invalidates.
        #expect(TrackingGeometry.reaction(for: .windowTitleChanged(42, 222), anchor: anchor) == .invalidated)
        #expect(TrackingGeometry.reaction(for: .userEscape, anchor: anchor) == .invalidated)
        // Window hide pauses and restores inside 30s, expires after 30s.
        let t0 = Date(timeIntervalSince1970: 1000)
        anchor.state = .pausedWindowHidden
        anchor.hiddenAt = t0
        #expect(TrackingGeometry.reaction(for: .windowRestored(42, 111, t0.addingTimeInterval(10)), anchor: anchor) == .active)
        #expect(TrackingGeometry.reaction(for: .windowRestored(42, 111, t0.addingTimeInterval(45)), anchor: anchor) == .invalidated)
    }

    @Test func anchorTrackerAXAndWindowDeltaTiers() async {
        let displayCG = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let initRect = NormalizedRect(x: 0.2, y: 0.2, width: 0.1, height: 0.05)!
        let mark = DrawMark(turnId: .new(), displayId: 1, kind: .box, anchor: initRect.origin, rect: initRect)
        let anchor = TrackedAnchor(
            mark: mark,
            displayId: 1,
            windowId: 55,
            ownerPid: 10,
            windowTitleHash: 7,
            windowFrameCG: CGRect(x: 100, y: 100, width: 600, height: 500),
            initialRect: initRect
        )

        // Tier 1: AX bounds re-query wins with exact 0.0 px drift!
        let axTracker = AnchorTracker(axBoundsQuery: { _ in CGRect(x: 300, y: 400, width: 100, height: 50) })
        await axTracker.track(anchor: anchor)
        let axUpdates = await axTracker.updateWithoutPixels(displayFrameCG: displayCG)
        #expect(axUpdates.count == 1)
        #expect(axUpdates[0].strategy == .axBounds)
        #expect(abs(axUpdates[0].anchor.lastRect.x - 0.3) < 1e-6)
        #expect(abs(axUpdates[0].anchor.lastRect.y - 0.4) < 1e-6)

        // Tier 2: Window geometry drag shifts marks without any screenshot!
        let winTracker = AnchorTracker(windowFrameQuery: { _ in
            WindowMetadata(windowId: 55, ownerPid: 10, title: nil, frameCG: CGRect(x: 200, y: 150, width: 600, height: 500), isOnScreen: true)
        })
        let noTitleAnchor = TrackedAnchor(
            mark: mark,
            displayId: 1,
            windowId: 55,
            ownerPid: 10,
            windowTitleHash: nil,
            windowFrameCG: CGRect(x: 100, y: 100, width: 600, height: 500),
            initialRect: initRect
        )
        await winTracker.track(anchor: noTitleAnchor)
        let winUpdates = await winTracker.updateWithoutPixels(displayFrameCG: displayCG)
        #expect(winUpdates.count == 1)
        #expect(winUpdates[0].strategy == .windowDelta)
        #expect(abs(winUpdates[0].anchor.lastRect.x - 0.3) < 1e-6)
        #expect(abs(winUpdates[0].anchor.lastRect.y - 0.25) < 1e-6)
    }

    @Test func anchorTrackerDiagonalScrollRegistrationZeroDrift() async {
        // Content moves +32 px right (+0.10) and +14 px down (+0.07) in top-left coords!
        let keyframe = makeShiftedGrayBuffer(shiftX: 0, shiftY: 0)

        let initRect = NormalizedRect(x: 0.40, y: 0.40, width: 0.08, height: 0.08)!
        let mark = DrawMark(turnId: .new(), displayId: 1, kind: .point, anchor: initRect.center, rect: initRect)
        let anchor = TrackedAnchor(mark: mark, displayId: 1, initialRect: initRect)

        let tracker = AnchorTracker()
        await tracker.track(anchor: anchor, keyframeGrayBuffer: keyframe)

        // Run 10 repeated updates against the SAME anchored keyframe -> zero cumulative drift!
        var lastUpdate: TrackingUpdate?
        for _ in 0..<10 {
            let scrolled = makeShiftedGrayBuffer(shiftX: 32, shiftY: 14)
            let updates = await tracker.updateWithPixelBuffer(scrolled, displayId: 1)
            #expect(updates.count == 1)
            lastUpdate = updates.first
        }
        guard let update = lastUpdate else {
            Issue.record("Missing tracking update")
            return
        }
        #expect(update.strategy == .visionRegistration)
        #expect(abs(update.anchor.lastRect.x - 0.50) < 0.02)
        #expect(abs(update.anchor.lastRect.y - 0.47) < 0.02)

        // Reverse diagonal shift (-16 px left = -0.05, +20 px down = +0.10) verifies independent X/Y signs!
        let reverseBuf = makeShiftedGrayBuffer(shiftX: -16, shiftY: 20)
        let revUpdates = await tracker.updateWithPixelBuffer(reverseBuf, displayId: 1)
        #expect(revUpdates.count == 1)
        #expect(abs(revUpdates[0].anchor.lastRect.x - 0.35) < 0.02)
        #expect(abs(revUpdates[0].anchor.lastRect.y - 0.50) < 0.02)
    }
}

@Suite("Text reading limit")
struct OCRLimitTests {
    /// A cold start can take many seconds. Whatever Vision is doing, the caller gets an answer on time.
    @Test func theTimeLimitHoldsWhileVisionIsStillLoading() async throws {
        let context = CGContext(
            data: nil, width: 3000, height: 2000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let started = ContinuousClock.now
        let image = try #require(context.makeImage())
        do {
            let tokens = try await VisionOCREngine().recognize(in: image, timeoutSeconds: 0.3)
            #expect(tokens.isEmpty)
        } catch let error as AppError {
            #expect(error.code == .timeout)
        }
        #expect(started.duration(to: .now) < .seconds(1.5))
    }
}

extension OCROverlayAndTrackerTests {
    @Test func windowTitlesMatchAcrossBrowserSuffixesButNotPages() {
        let chrome = "com.google.Chrome", notes = "com.apple.Notes"
        #expect(ScreenSource.titlesMatch("Docs - Google Chrome - Sam", "Docs", bundleID: chrome))
        #expect(ScreenSource.titlesMatch("Docs", "Docs \u{2014} Personal", bundleID: "com.apple.Safari"))
        #expect(!ScreenSource.titlesMatch("Bank - Google Chrome", "Docs", bundleID: chrome))
        #expect(!ScreenSource.titlesMatch("Docs private - Google Chrome", "Docs", bundleID: chrome))
        #expect(!ScreenSource.titlesMatch(nil, "Docs", bundleID: chrome))
        #expect(ScreenSource.titlesMatch("Note", nil, bundleID: notes))
        #expect(!ScreenSource.titlesMatch("Note", "Other", bundleID: notes))
        #expect(AXGroundingProvider.sameFrame(CGRect(x: 0, y: 33, width: 800, height: 600), CGRect(x: 0, y: 33.5, width: 800, height: 599.5)))
        #expect(!AXGroundingProvider.sameFrame(CGRect(x: 0, y: 33, width: 800, height: 600), CGRect(x: 40, y: 33, width: 800, height: 600)))
    }

    @Test func maskedQuestionAndTrackingHaveSeparateLifetimes() async throws {
        let engine = ScreenCaptureEngine()
        let service = VisionService(captureEngine: engine)
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 180)
        let window = WindowMetadata(windowId: 42, ownerPid: 11, bundleId: "demo", title: "Fixture", layer: 0, frameCG: bounds)
        let box = NormalizedRect(x: 0.08, y: 0.3, width: 0.33, height: 0.23)!
        func master(_ digit: String, time: Double) -> MasterCaptureRecord {
            let image = renderSyntheticTextImage(text: "Account " + digit)
            let env = CaptureEnvelope(displayId: 7, logicalFrameCG: bounds,
                capturePixels: PixelSize(width: 600, height: 180)!, backingScaleFactor: 1,
                windowId: 42, windowTitleHash: window.titleHash, bundleId: "demo", capturedAt: Date(timeIntervalSince1970: time))
            return MasterCaptureRecord(envelope: env, image: image, signature: nil, redacted: false,
                                       windowMetadata: window, frameUnchanged: true)
        }
        let a = master("8", time: 10), b = master("9", time: 11)
        let ax = AXTreeSnapshot(windowId: 42, ownerPid: 11, windowTitleHash: window.titleHash,
            elements: [elementForFrame()], secureFieldRectsCG: [])
        let first = try await service.prepareFrame(master: a, ax: ax,
            tokens: [OCRToken(text: "Marker8", rect: box, confidence: 1)], origin: nil)
        let initial = await service.prepareGroundingBundle(query: "Marker8", for: first)
        #expect(initial.compactPromptIndex.contains("Marker8"))
        #expect(try await service.capture(displayId: 7, mode: .cached) == first)
        await #expect(throws: AppError.self) { try await service.capture(displayId: 8, mode: .cached) }
        let second = try await service.prepareFrame(master: b, ax: ax, tokens: nil, origin: nil)
        #expect(first.jpegData != second.jpegData)
        #expect(second.ocrSummary == nil)
        let updated = await service.prepareGroundingBundle(query: "Marker8", for: second)
        #expect(!updated.compactPromptIndex.contains("Marker8"))
        #expect(updated.compactPromptIndex.contains("KeepAX"))
        #expect(await service.buildPass2ROICrop(for: first, around: box, reasons: [.lowConfidence]) == nil)
        #expect(await service.buildPass2ROICrop(for: second, around: box, reasons: [.lowConfidence]) != nil)
        #expect(try await service.ground(target: "KeepAX", in: first).isEmpty)
        _ = try await service.prepareFrame(master: b, ax: ax, tokens: nil, origin: nil, now: .now.advanced(by: .seconds(-31)))
        await #expect(throws: AppError.self) { try await service.capture(displayId: 7, mode: .cached) }
        await service.invalidateCaches()
        #expect(await service.buildPass2ROICrop(for: second, around: box, reasons: [.lowConfidence]) == nil)
    }

    private func elementForFrame() -> AXElementSnapshot {
        AXElementSnapshot(role: "AXButton", label: "KeepAX", frameCG: CGRect(x: 430, y: 80, width: 50, height: 40),
            rectNorm: NormalizedRect(x: 0.72, y: 0.44, width: 0.08, height: 0.22)!)
    }
}
