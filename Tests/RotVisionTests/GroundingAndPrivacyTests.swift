import CoreGraphics
import Foundation
import ScreenCaptureKit
import Testing
import RotCore
@testable import RotVision

@Suite("AX Matching, IoU Dedup, Fusion & Privacy Redaction")
struct GroundingAndPrivacyTests {
    private func element(_ label: String, x: Double, y: Double, w: Double = 0.06, h: Double = 0.04, role: String = "AXButton", secure: Bool = false) -> AXElementSnapshot {
        AXElementSnapshot(
            role: role,
            label: label,
            frameCG: CGRect(x: x * 1000, y: y * 1000, width: w * 1000, height: h * 1000),
            rectNorm: NormalizedRect(x: x, y: y, width: w, height: h)!,
            isSecureField: secure
        )
    }

    @Test func saveAndCloseConjunctionAndDirectionalDisambiguation() {
        let items = [
            element("Save and Close", x: 0.70, y: 0.80, w: 0.12),
            element("Edit", x: 0.10, y: 0.20, w: 0.05),
            element("Edit", x: 0.80, y: 0.20, w: 0.05),
            // Two tiny adjacent 16px-wide toolbar icons on 3024px (~0.0053 wide) must NOT merge!
            element("Bold", x: 0.100, y: 0.05, w: 0.005, h: 0.02),
            element("Bold", x: 0.107, y: 0.05, w: 0.005, h: 0.02),
            // Full-window wrapper must be ignored, large 0.55x0.55 board must be KEPT!
            element("Window", x: 0.0, y: 0.0, w: 0.99, h: 0.99, role: "AXGroup"),
            element("Black queen d8", x: 0.25, y: 0.10, w: 0.50, h: 0.50, role: "AXButton")
        ]

        let saveClose = AXLabelMatcher.match(query: "Point to the Save and Close button.", elements: items)
        #expect(saveClose.count == 1)
        #expect(saveClose[0].label == "Save and Close")

        let rightmost = AXLabelMatcher.match(query: "Highlight the rightmost Edit button", elements: items)
        #expect(rightmost.count == 1)
        #expect(rightmost[0].point.x > 0.75)

        let leftmostBold = AXLabelMatcher.match(
            query: "leftmost Bold icon",
            elements: items,
            displayPixels: PixelSize(width: 3024, height: 1964)!
        )
        #expect(leftmostBold.count == 1)
        #expect(leftmostBold[0].point.x < 0.106)

        // Large non-standard board element is NOT dropped by v1's 0.40/0.35 cap.
        let queen = AXLabelMatcher.match(query: "black queen", elements: items)
        #expect(queen.count == 1 && queen[0].label == "Black queen d8")

        // Full-window wrapper ignored.
        let wrapper = AXLabelMatcher.match(query: "Window", elements: items)
        #expect(wrapper.isEmpty)
    }

    @Test func spatialDeduplicatorMergesAXAndOCRAccurately() {
        let ax = [element("Export", x: 0.80, y: 0.05, w: 0.08, h: 0.04)]
        let ocr = [
            OCRToken(text: "Exp0rt", rect: NormalizedRect(x: 0.802, y: 0.051, width: 0.078, height: 0.039)!, confidence: 0.90),
            OCRToken(text: "Cancel", rect: NormalizedRect(x: 0.60, y: 0.05, width: 0.08, height: 0.04)!, confidence: 0.92)
        ]
        let merged = SpatialDeduplicator.merge(axItems: ax, ocrItems: ocr, iouThreshold: 0.55)
        #expect(merged.count == 2)
        let export = merged.first { $0.label == "Export" }!
        #expect(export.source == "ax+vision")
        #expect(export.rect == ax[0].rectNorm) // AX geometry stays canonical.
    }

    @Test func fusionZoomTriggersAndAbstention() {
        let tiny = NormalizedRect(x: 0.40, y: 0.40, width: 0.01, height: 0.01)!
        let reasons = FusionEngine.shouldTriggerZoom(
            targetRect: tiny,
            targetPoint: tiny.center,
            confidence: 0.65,
            modelNeedsZoom: true,
            query: "Point to Black's queen on this chess board",
            named: [], allCandidates: []
        )
        #expect(reasons.contains(.tinyArea))
        #expect(reasons.contains(.lowConfidence))
        #expect(reasons.contains(.modelRequested))
        #expect(reasons.contains(.denseGridKeyword))

        // Only a control with the target's name can disagree. Anything else on screen used to force a closer look every time.
        let far = GroundCandidate(id: "far", label: "Wi-Fi", point: NormalizedPoint(x: 0.9, y: 0.01)!,
                                  rect: NormalizedRect(x: 0.89, y: 0, width: 0.02, height: 0.02)!, confidence: 0.96, source: "accessibility")
        func looksCloser(named: [GroundCandidate]) -> Bool {
            !FusionEngine.shouldTriggerZoom(targetRect: nil, targetPoint: NormalizedPoint(x: 0.3, y: 0.3)!, confidence: 0.9, modelNeedsZoom: false,
                                            query: "Address bar", named: named, allCandidates: [far]).isEmpty
        }
        #expect(!looksCloser(named: []) && looksCloser(named: [far]))

        // Low-confidence single pass abstains cleanly.
        let abstained = FusionEngine.fuse(
            tier01Candidates: [],
            pass1Label: "Undo",
            pass1Point: NormalizedPoint(x: 0.2, y: 0.2)!,
            pass1Confidence: 0.42
        )
        if case .abstain = abstained { } else { Issue.record("Expected abstention") }

        // SoM ref_id snaps to exact AX box center.
        let axCand = GroundCandidate(
            id: "ax-1",
            label: "Save",
            point: NormalizedPoint(x: 0.85, y: 0.90)!,
            rect: NormalizedRect(x: 0.80, y: 0.88, width: 0.10, height: 0.04)!,
            confidence: 0.96,
            source: "accessibility"
        )
        let somRes = FusionEngine.fuse(tier01Candidates: [axCand], somLookup: [7: axCand], pass1RefId: 7)
        if case .grounded(let g) = somRes {
            #expect(g.point == axCand.rect!.center)
            #expect(g.source == "som+accessibility")
        } else { Issue.record("Expected SoM grounded match") }

        // Pass 2 overrides Pass 1 when confident.
        let p2 = FusionEngine.fuse(
            tier01Candidates: [],
            pass1Label: "e8",
            pass1Point: NormalizedPoint(x: 0.52, y: 0.12)!,
            pass1Box: NormalizedRect(x: 0.50, y: 0.10, width: 0.05, height: 0.05)!,
            pass1Confidence: 0.72,
            pass2Label: "d8",
            pass2Point: NormalizedPoint(x: 0.45, y: 0.12)!,
            pass2Box: NormalizedRect(x: 0.425, y: 0.10, width: 0.05, height: 0.05)!,
            pass2Confidence: 0.93
        )
        if case .grounded(let g) = p2 {
            #expect(g.label == "d8")
            #expect(abs(g.point.x - 0.45) < 1e-6)
        } else { Issue.record("Expected Pass 2 grounded match") }

        // Exclusion occlusion check.
        let notch = NormalizedRect(x: 0.35, y: 0.0, width: 0.30, height: 0.08)!
        #expect(FusionEngine.isOccluded(point: NormalizedPoint(x: 0.50, y: 0.05)!, exclusionRects: [notch]))
        #expect(!FusionEngine.isOccluded(point: NormalizedPoint(x: 0.50, y: 0.50)!, exclusionRects: [notch]))
    }

    @Test func privacyRedactorBlacksOutSecureFieldPixels() {
        let width = 200
        let height = 100
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // Fill entire image bright white.
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let original = ctx.makeImage()!

        // Password box in CG top-left coordinates: top quarter left half.
        let secureBox = CGRect(x: 20, y: 10, width: 60, height: 20)
        let masked = PrivacyRedactor.cover(
            original, areas: [CGPath(rect: secureBox, transform: nil)], displayFrameCG: CGRect(x: 0, y: 0, width: 200, height: 100)
        )!

        // Read back raw pixels to confirm the password field is dark gray and outside stays white.
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let readCtx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        readCtx.draw(masked, in: CGRect(x: 0, y: 0, width: width, height: height))

        // CG top-left (x=50, y=20) is row 20 from top in RGBA buffer written by CGContext draw.
        let insideOffset = (20 * width + 50) * 4
        let outsideOffset = (80 * width + 150) * 4
        #expect(pixels[insideOffset] < 60)      // redacted dark gray
        #expect(pixels[outsideOffset] > 245)    // untouched white

        #expect(PrivacyRedactor.isWindowBlocked(bundleId: "com.1password.1password"))
        #expect(PrivacyRedactor.isWindowBlocked(bundleId: "com.apple.Passwords"))
        #expect(PrivacyRedactor.isWindowBlocked(bundleId: "COM.APPLE.SECURITYAGENT"))
        #expect(!PrivacyRedactor.isWindowBlocked(bundleId: "com.apple.Safari"))
    }

    @Test func frameDiffAndErrorMapper() {
        let sameA = FrameDiffSignature(luma: [UInt8](repeating: 128, count: 32 * 18))
        let sameB = FrameDiffSignature(luma: [UInt8](repeating: 130, count: 32 * 18))
        var different = [UInt8](repeating: 128, count: 32 * 18)
        for i in 0..<80 { different[i] = 240 }
        let diffSig = FrameDiffSignature(luma: different)

        #expect(sameA.isEquivalent(to: sameB))
        #expect(!sameA.isEquivalent(to: diffSig))

        let declined = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        let mapped = CaptureErrorMapper.map(declined)
        #expect(mapped.code == .permissionDenied)
        #expect(mapped.userMessage.contains("System Settings"))
        #expect(!mapped.retryable)
    }
}
