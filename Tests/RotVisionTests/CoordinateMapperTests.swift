import CoreGraphics
import Foundation
import Testing
import RotCore
@testable import RotVision

@Suite("CoordinateMapper — 6 spaces & multi-display")
struct CoordinateMapperTests {
    // Primary MBP 14" (0,0,1512,982); Secondary 27" left & 200pt higher (-2560,-200,2560,1440)
    private let primaryHeight: CGFloat = 982
    private let primaryCG = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let secondaryCG = CGRect(x: -2560, y: -200, width: 2560, height: 1440)
    private let secondaryAK = CGRect(x: -2560, y: -258, width: 2560, height: 1440)

    @Test func unequalHeightNegativeOriginRoundTrip() {
        #expect(CoordinateMapper.cgRectToAppKit(secondaryCG, primaryHeight: primaryHeight) == secondaryAK)
        #expect(CoordinateMapper.appKitRectToCG(secondaryAK, primaryHeight: primaryHeight) == secondaryCG)

        let norm = NormalizedPoint(x: 0.25, y: 0.10)!
        let cg = CoordinateMapper.normalizedToCGPoint(norm, in: secondaryCG)
        let ak = CoordinateMapper.normalizedToAppKitPoint(norm, displayFrameAppKit: secondaryAK)
        #expect(abs(cg.x - (-1920)) < 0.001)
        #expect(abs(cg.y - (-56)) < 0.001)
        #expect(abs(ak.x - (-1920)) < 0.001)
        #expect(abs(ak.y - 1038) < 0.001)

        // Primary-height Y-flip must match CG exactly (using secondary height would be off by 458 pt!)
        let convertedCG = CoordinateMapper.appKitPointToCG(ak, primaryHeight: primaryHeight)
        #expect(hypot(convertedCG.x - cg.x, convertedCG.y - cg.y) <= 0.001)

        // Round-trip back to [0, 1]
        let fromAK = CoordinateMapper.appKitPointToNormalized(ak, displayFrameAppKit: secondaryAK)
        let fromCG = CoordinateMapper.cgPointToNormalized(cg, in: secondaryCG)
        #expect(abs(fromAK.x - norm.x) < 1e-6 && abs(fromAK.y - norm.y) < 1e-6)
        #expect(abs(fromCG.x - norm.x) < 1e-6 && abs(fromCG.y - norm.y) < 1e-6)
    }

    @Test func allSixSpacesWithinOnePoint() {
        let captureSize = PixelSize(width: 5120, height: 2880)!
        let original = NormalizedRect(x: 0.18, y: 0.34, width: 0.22, height: 0.15)!

        // AppKit
        let akRect = CoordinateMapper.normalizedToAppKitRect(original, displayFrameAppKit: secondaryAK)
        let backFromAK = CoordinateMapper.appKitRectToNormalized(akRect, displayFrameAppKit: secondaryAK)!
        #expect(abs((backFromAK.x - original.x) * 2560) <= 0.5)
        #expect(abs((backFromAK.y - original.y) * 1440) <= 0.5)

        // CG Global
        let cgRect = CoordinateMapper.normalizedToCGRect(original, in: secondaryCG)
        let backFromCG = CoordinateMapper.cgRectToNormalizedClipped(cgRect, in: secondaryCG)!
        #expect(abs((backFromCG.x - original.x) * 2560) <= 0.5)
        #expect(abs((backFromCG.y - original.y) * 1440) <= 0.5)

        // Display-local
        let localPt = CoordinateMapper.normalizedToDisplayLocalPoint(original.center, displaySize: secondaryCG.size)
        let backFromLocal = CoordinateMapper.displayLocalPointToNormalized(localPt, displaySize: secondaryCG.size)
        #expect(abs((backFromLocal.x - original.center.x) * 2560) <= 0.5)

        // Capture pixels
        let pxRect = CoordinateMapper.normalizedToCapturePixelRect(original, size: captureSize)
        let backFromPx = CoordinateMapper.capturePixelRectToNormalized(pxRect, size: captureSize)
        #expect(abs((backFromPx.maxX - original.maxX) * 5120) <= 1.0)
        #expect(abs((backFromPx.maxY - original.maxY) * 2880) <= 1.0)

        // Vision Y-up
        let visRect = CoordinateMapper.normalizedToVisionRect(original)
        let backFromVis = CoordinateMapper.visionRectToNormalized(visRect)!
        #expect(abs(backFromVis.x - original.x) < 1e-6)
        #expect(abs(backFromVis.y - original.y) < 1e-6)
        #expect(abs(backFromVis.width - original.width) < 1e-6)
        #expect(abs(backFromVis.height - original.height) < 1e-6)
    }

    @Test func cgEventEdgeClampingPreventsAdjacentDisplaySpill() {
        let env = CaptureEnvelope(
            displayId: 2,
            logicalFrameCG: secondaryCG,
            capturePixels: PixelSize(width: 5120, height: 2880)!,
            backingScaleFactor: 2.0
        )
        let edge = CoordinateMapper.cgEventPoint(for: NormalizedPoint(x: 1.0, y: 1.0)!, in: env)
        // Secondary maxX is 0.0; clamped by 1/2.0 = 0.5 pt strictly inside secondary!
        #expect(edge.x == -0.5)
        #expect(edge.y == 1239.5)
        #expect(edge.x < secondaryCG.maxX)
        #expect(edge.y < secondaryCG.maxY)
    }

    @Test func cgRectClippingPreservesEdgeOverhangingControls() {
        let overhanging = CGRect(x: -40, y: 100, width: 140, height: 50)
        let clipped = CoordinateMapper.cgRectToNormalizedClipped(overhanging, in: primaryCG)
        #expect(clipped != nil)
        #expect(clipped!.x == 0.0)
        #expect(abs(clipped!.width - 100.0 / 1512.0) < 1e-6)
        #expect(clipped!.maxX <= 1.0)
    }

    @Test func providerCoordinateAdaptersAxisOrderGolden() {
        // Gemini [y, x] vs [x, y]
        let gyx = CoordinateMapper.modelPointToNormalized(first: 250, second: 750, space: .geminiYX1000)
        #expect(abs(gyx.x - 0.75) < 1e-6 && abs(gyx.y - 0.25) < 1e-6)

        let gxy = CoordinateMapper.modelPointToNormalized(first: 250, second: 750, space: .geminiXY1000)
        #expect(abs(gxy.x - 0.25) < 1e-6 && abs(gxy.y - 0.75) < 1e-6)

        let geminiBox = CoordinateMapper.modelBoxToNormalized((100, 300, 400, 800), space: .geminiYX1000)
        #expect(abs(geminiBox.x - 0.3) < 1e-6)
        #expect(abs(geminiBox.y - 0.1) < 1e-6)
        #expect(abs(geminiBox.width - 0.5) < 1e-6)
        #expect(abs(geminiBox.height - 0.3) < 1e-6)

        // Qwen3-VL [x, y] 0..1000
        let q3 = CoordinateMapper.modelBoxToNormalized((300, 100, 800, 400), space: .qwen1000)
        #expect(q3 == geminiBox)

        // Qwen2.5-VL smart_resize absolute pixels
        let q25 = CoordinateMapper.modelPointToNormalized(first: 448, second: 224, space: .qwenSmartResize(width: 896, height: 448))
        #expect(abs(q25.x - 0.5) < 1e-6 && abs(q25.y - 0.5) < 1e-6)

        // Claude sent-image pixels
        let cl = CoordinateMapper.modelPointToNormalized(first: 784, second: 490, space: .claudePixels(width: 1568, height: 980))
        #expect(abs(cl.x - 0.5) < 1e-6 && abs(cl.y - 0.5) < 1e-6)

        // OpenAI high-detail tile scaling (5K -> fit 2048 -> short side 768 -> 1365x768)
        let scaled = CoordinateMapper.openAIHighDetailSize(for: PixelSize(width: 5120, height: 2880)!)
        #expect(scaled.scaled.height == 768)
        #expect(scaled.scaled.width == 1365)
        #expect(scaled.tiles512 == 6)
    }

    @Test func roiCropInverseTransformWithRulerMargins() {
        let env = CaptureEnvelope(
            displayId: 1,
            logicalFrameCG: primaryCG,
            capturePixels: PixelSize(width: 3024, height: 1964)!,
            backingScaleFactor: 2.0
        )
        let target = NormalizedRect(x: 0.40, y: 0.20, width: 0.05, height: 0.05)!
        let crop = CoordinateMapper.makeROICrop(
            around: target,
            paddingFactor: 3.0,
            envelope: env,
            marginX: 0.06,
            marginY: 0.06
        )
        #expect(crop.sourceRect.maxX <= 1.0 && crop.sourceRect.maxY <= 1.0)

        // Exact center of padded crop image (500, 500) must map back to center of sourceRect!
        let recovered = CoordinateMapper.roiModelPointToDisplay(
            first: 500,
            second: 500,
            space: .qwen1000,
            crop: crop
        )
        #expect(abs(recovered.x - crop.sourceRect.center.x) < 1e-6)
        #expect(abs(recovered.y - crop.sourceRect.center.y) < 1e-6)

        // Margin boundary (60, 60) maps to sourceRect top-left (x, y).
        let topLeft = CoordinateMapper.roiModelPointToDisplay(
            first: 60,
            second: 60,
            space: .geminiXY1000,
            crop: crop
        )
        #expect(abs(topLeft.x - crop.sourceRect.x) < 1e-6)
        #expect(abs(topLeft.y - crop.sourceRect.y) < 1e-6)
    }

    @Test func displaySelectionByWindowAndTwinIDs() {
        let d1 = DisplayDescriptor(
            displayId: 101,
            logicalFrameCG: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            appKitFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            capturePixels: PixelSize(width: 3840, height: 2160)!,
            backingScaleFactor: 2.0,
            isPrimary: true
        )
        let d2 = DisplayDescriptor(
            displayId: 202,
            logicalFrameCG: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
            appKitFrame: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
            capturePixels: PixelSize(width: 3840, height: 2160)!,
            backingScaleFactor: 2.0,
            isPrimary: false
        )
        // Focused window on display 202, mouse resting on display 101 -> picks 202!
        let picked = CoordinateMapper.selectDisplayId(
            displays: [d1, d2],
            focusedWindowFrameCG: CGRect(x: 2100, y: 100, width: 1200, height: 800),
            mouseLocationCG: CGPoint(x: 400, y: 400),
            preferCursor: false
        )
        #expect(picked == 202)

        // Explicit cursor preference picks 101.
        let cursorPicked = CoordinateMapper.selectDisplayId(
            displays: [d1, d2],
            focusedWindowFrameCG: CGRect(x: 2100, y: 100, width: 1200, height: 800),
            mouseLocationCG: CGPoint(x: 400, y: 400),
            preferCursor: true
        )
        #expect(cursorPicked == 101)
    }
}
