import AppKit
import CoreGraphics
import Foundation
import RotCore

/// Canonical metadata describing one physical or virtual display across AppKit, CG, and capture pixels.
public struct DisplayDescriptor: Sendable, Equatable, Codable, Identifiable {
    public var id: CGDirectDisplayID { displayId }
    public let displayId: CGDirectDisplayID
    /// Global CoreGraphics frame (origin = top-left of primary display, Y grows downward; may be negative).
    public let logicalFrameCG: CGRect
    /// Global AppKit frame (origin = bottom-left of primary display, Y grows upward; may be negative).
    public let appKitFrame: CGRect
    /// Native capture pixel dimensions (from CGDisplayMode or logicalFrame * backingScaleFactor).
    public let capturePixels: PixelSize
    public let backingScaleFactor: Double
    public let isPrimary: Bool

    public init(
        displayId: CGDirectDisplayID,
        logicalFrameCG: CGRect,
        appKitFrame: CGRect,
        capturePixels: PixelSize,
        backingScaleFactor: Double,
        isPrimary: Bool
    ) {
        self.displayId = displayId
        self.logicalFrameCG = logicalFrameCG
        self.appKitFrame = appKitFrame
        self.capturePixels = capturePixels
        self.backingScaleFactor = max(1.0, backingScaleFactor)
        self.isPrimary = isPrimary
    }

    public func toEnvelope(
        windowId: CGWindowID? = nil,
        windowTitleHash: Int? = nil,
        bundleId: String? = nil,
        capturedAt: Date = Date()
    ) -> CaptureEnvelope {
        CaptureEnvelope(
            displayId: displayId,
            logicalFrameCG: logicalFrameCG,
            capturePixels: capturePixels,
            backingScaleFactor: backingScaleFactor,
            windowId: windowId,
            windowTitleHash: windowTitleHash,
            bundleId: bundleId,
            capturedAt: capturedAt
        )
    }
}

/// Provider-specific coordinate formats mapped canonically to/from `NormalizedPoint`/`NormalizedRect`.
public enum ModelCoordinateSpace: Sendable, Equatable {
    /// Gemini bounding box / pointing in [0, 1000] with [y, x] order.
    case geminiYX1000
    /// Gemini pointing explicitly prompted in [0, 1000] with [x, y] order.
    case geminiXY1000
    /// Qwen3-VL normalized [0, 1000] with [x, y] order.
    case qwen1000
    /// Qwen2.5-VL absolute pixels in the `smart_resize` preprocessed grid.
    case qwenSmartResize(width: Int, height: Int)
    /// Anthropic Claude absolute pixels in the exact image sent to the model.
    case claudePixels(width: Int, height: Int)
    /// OpenAI CUA/GPT absolute pixels in the exact scaled image sent to the model.
    case openAITiles(width: Int, height: Int)
}

/// Geometry of a Pass-2 ROI zoom crop, including optional outer ruler margin fractions.
public struct ROICropDescriptor: Sendable, Equatable, Codable {
    /// Region of the full display (top-left normalized [0, 1]) captured inside the ROI content area.
    public let sourceRect: NormalizedRect
    /// Left/right border margin fraction of the padded crop image reserved for coordinate ruler ticks.
    public let marginX: Double
    /// Top/bottom border margin fraction of the padded crop image reserved for coordinate ruler ticks.
    public let marginY: Double
    /// Pixel dimensions of the unpadded crop from the master CGImage.
    public let cropPixels: PixelSize

    public init(
        sourceRect: NormalizedRect,
        marginX: Double = 0.0,
        marginY: Double = 0.0,
        cropPixels: PixelSize
    ) {
        self.sourceRect = sourceRect
        self.marginX = min(0.25, max(0.0, marginX))
        self.marginY = min(0.25, max(0.0, marginY))
        self.cropPixels = cropPixels
    }
}

/// SINGLE source of truth for all 6 macOS & VLM coordinate spaces (C5).
/// Pivots every conversion through display-normalized `[0, 1]` top-left Y-down coordinates.
public enum CoordinateMapper {

    // MARK: - 1. AppKit Global <-> CoreGraphics / AX / SCK Global (Primary-Height Y-Flip)

    /// Converts an AppKit global point (Y-up, primary bottom-left) to CG/AX global (Y-down, primary top-left).
    /// Always uses `primaryHeight` (CGMainDisplayID height), NEVER the secondary display's height.
    public static func appKitPointToCG(_ point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// Converts a CG/AX global point (Y-down, primary top-left) to AppKit global (Y-up, primary bottom-left).
    public static func cgPointToAppKit(_ point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// Converts an AppKit global rect to CG/AX global rect using the primary display's height.
    public static func appKitRectToCG(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Converts a CG/AX global rect to AppKit global rect using the primary display's height.
    public static func cgRectToAppKit(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    // MARK: - 2. AppKit Global <-> Display-Normalized [0, 1] Top-Left

    public static func appKitPointToNormalized(_ point: CGPoint, displayFrameAppKit frame: CGRect) -> NormalizedPoint {
        guard frame.width > 0, frame.height > 0 else { return .clamped(x: 0, y: 0) }
        return .clamped(
            x: Double((point.x - frame.minX) / frame.width),
            y: Double((frame.maxY - point.y) / frame.height)
        )
    }

    public static func normalizedToAppKitPoint(_ point: NormalizedPoint, displayFrameAppKit frame: CGRect) -> CGPoint {
        CGPoint(
            x: frame.minX + point.x * frame.width,
            y: frame.maxY - point.y * frame.height
        )
    }

    public static func appKitRectToNormalized(_ rect: CGRect, displayFrameAppKit frame: CGRect) -> NormalizedRect? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        let clipped = rect.intersection(frame)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width > 0, clipped.height > 0 else { return nil }
        return NormalizedRect.clamped(
            x: Double((clipped.minX - frame.minX) / frame.width),
            y: Double((frame.maxY - clipped.maxY) / frame.height),
            width: Double(clipped.width / frame.width),
            height: Double(clipped.height / frame.height)
        )
    }

    public static func normalizedToAppKitRect(_ rect: NormalizedRect, displayFrameAppKit frame: CGRect) -> CGRect {
        CGRect(
            x: frame.minX + rect.x * frame.width,
            y: frame.maxY - (rect.y + rect.height) * frame.height,
            width: rect.width * frame.width,
            height: rect.height * frame.height
        )
    }

    // MARK: - 3. CG / AX / SCK Global <-> Display-Normalized [0, 1] Top-Left

    public static func cgPointToNormalized(_ point: CGPoint, in displayFrameCG: CGRect) -> NormalizedPoint {
        guard displayFrameCG.width > 0, displayFrameCG.height > 0 else { return .clamped(x: 0, y: 0) }
        return .clamped(
            x: Double((point.x - displayFrameCG.minX) / displayFrameCG.width),
            y: Double((point.y - displayFrameCG.minY) / displayFrameCG.height)
        )
    }

    public static func normalizedToCGPoint(_ point: NormalizedPoint, in displayFrameCG: CGRect) -> CGPoint {
        CGPoint(
            x: displayFrameCG.minX + point.x * displayFrameCG.width,
            y: displayFrameCG.minY + point.y * displayFrameCG.height
        )
    }

    /// Clips `rect` to `displayFrameCG` via `.intersection` (never rejects edge-clipped controls).
    public static func cgRectToNormalizedClipped(_ rect: CGRect, in displayFrameCG: CGRect) -> NormalizedRect? {
        guard displayFrameCG.width > 0, displayFrameCG.height > 0 else { return nil }
        let clipped = rect.intersection(displayFrameCG)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width > 0, clipped.height > 0 else { return nil }
        return NormalizedRect.clamped(
            x: Double((clipped.minX - displayFrameCG.minX) / displayFrameCG.width),
            y: Double((clipped.minY - displayFrameCG.minY) / displayFrameCG.height),
            width: Double(clipped.width / displayFrameCG.width),
            height: Double(clipped.height / displayFrameCG.height)
        )
    }

    public static func normalizedToCGRect(_ rect: NormalizedRect, in displayFrameCG: CGRect) -> CGRect {
        CGRect(
            x: displayFrameCG.minX + rect.x * displayFrameCG.width,
            y: displayFrameCG.minY + rect.y * displayFrameCG.height,
            width: rect.width * displayFrameCG.width,
            height: rect.height * displayFrameCG.height
        )
    }

    /// Exact `CGEvent` click target clamped strictly inside the display by `1 / backingScaleFactor`
    /// so `(1.0, 1.0)` never spills onto an adjacent display.
    public static func cgEventPoint(for point: NormalizedPoint, in envelope: CaptureEnvelope) -> CGPoint {
        cgEventPoint(
            for: point,
            displayFrameCG: envelope.logicalFrameCG,
            backingScaleFactor: envelope.backingScaleFactor
        )
    }

    public static func cgEventPoint(
        for point: NormalizedPoint,
        displayFrameCG: CGRect,
        backingScaleFactor: Double
    ) -> CGPoint {
        let safeScale = max(1.0, backingScaleFactor.isFinite ? backingScaleFactor : 1.0)
        let pixelStep = 1.0 / safeScale
        let maxOffsetX = max(0.0, displayFrameCG.width - pixelStep)
        let maxOffsetY = max(0.0, displayFrameCG.height - pixelStep)
        let u = min(1.0, max(0.0, point.x))
        let v = min(1.0, max(0.0, point.y))
        return CGPoint(
            x: displayFrameCG.minX + u * maxOffsetX,
            y: displayFrameCG.minY + v * maxOffsetY
        )
    }

    // MARK: - 4. Display-Local Points <-> Display-Normalized [0, 1] Top-Left

    public static func displayLocalPointToNormalized(_ point: CGPoint, displaySize: CGSize) -> NormalizedPoint {
        guard displaySize.width > 0, displaySize.height > 0 else { return .clamped(x: 0, y: 0) }
        return .clamped(x: Double(point.x / displaySize.width), y: Double(point.y / displaySize.height))
    }

    public static func normalizedToDisplayLocalPoint(_ point: NormalizedPoint, displaySize: CGSize) -> CGPoint {
        CGPoint(x: point.x * displaySize.width, y: point.y * displaySize.height)
    }

    // MARK: - 5. Capture Pixels <-> Display-Normalized [0, 1] Top-Left

    public static func capturePixelToNormalized(_ pixel: CGPoint, size: PixelSize) -> NormalizedPoint {
        .clamped(
            x: Double(pixel.x) / Double(size.width),
            y: Double(pixel.y) / Double(size.height)
        )
    }

    public static func normalizedToCapturePixel(_ point: NormalizedPoint, size: PixelSize) -> CGPoint {
        CGPoint(
            x: point.x * Double(size.width),
            y: point.y * Double(size.height)
        )
    }

    public static func capturePixelRectToNormalized(_ rect: CGRect, size: PixelSize) -> NormalizedRect {
        NormalizedRect.clamped(
            x: Double(rect.minX) / Double(size.width),
            y: Double(rect.minY) / Double(size.height),
            width: Double(rect.width) / Double(size.width),
            height: Double(rect.height) / Double(size.height)
        )
    }

    public static func normalizedToCapturePixelRect(_ rect: NormalizedRect, size: PixelSize) -> CGRect {
        CGRect(
            x: rect.x * Double(size.width),
            y: rect.y * Double(size.height),
            width: rect.width * Double(size.width),
            height: rect.height * Double(size.height)
        )
    }

    // MARK: - 6. Vision Normalized (Y-up bottom-left) <-> Display-Normalized (Y-down top-left)

    public static func visionRectToNormalized(_ visionBox: CGRect) -> NormalizedRect? {
        guard visionBox.width > 0, visionBox.height > 0 else { return nil }
        let clipped = visionBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clipped.isNull, !clipped.isEmpty else { return nil }
        return NormalizedRect.clamped(
            x: Double(clipped.minX),
            y: Double(1.0 - clipped.maxY),
            width: Double(clipped.width),
            height: Double(clipped.height)
        )
    }

    public static func normalizedToVisionRect(_ rect: NormalizedRect) -> CGRect {
        CGRect(
            x: rect.x,
            y: 1.0 - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    // MARK: - 7. Provider-Specific Model Coords <-> Normalized [0, 1] Top-Left

    /// Converts a pair of provider model coordinates into `NormalizedPoint`.
    /// For `.geminiYX1000`, `first` is `y` and `second` is `x`. For all others, `first` is `x` and `second` is `y`.
    public static func modelPointToNormalized(
        first: Double,
        second: Double,
        space: ModelCoordinateSpace
    ) -> NormalizedPoint {
        guard first.isFinite, second.isFinite else { return .clamped(x: 0, y: 0) }
        switch space {
        case .geminiYX1000:
            return .clamped(x: second / 1000.0, y: first / 1000.0)
        case .geminiXY1000, .qwen1000:
            return .clamped(x: first / 1000.0, y: second / 1000.0)
        case .qwenSmartResize(let width, let height),
             .claudePixels(let width, let height),
             .openAITiles(let width, let height):
            let w = max(1.0, Double(width))
            let h = max(1.0, Double(height))
            return .clamped(x: first / w, y: second / h)
        }
    }

    /// Converts a 4-tuple bounding box into `NormalizedRect`.
    /// `.geminiYX1000` expects `[yMin, xMin, yMax, xMax]`; all others expect `[xMin, yMin, xMax, yMax]`.
    public static func modelBoxToNormalized(
        _ box: (Double, Double, Double, Double),
        space: ModelCoordinateSpace
    ) -> NormalizedRect {
        let p0 = modelPointToNormalized(first: box.0, second: box.1, space: space)
        let p1 = modelPointToNormalized(first: box.2, second: box.3, space: space)
        let minX = min(p0.x, p1.x)
        let minY = min(p0.y, p1.y)
        let maxX = max(p0.x, p1.x)
        let maxY = max(p0.y, p1.y)
        return NormalizedRect.clamped(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public static func normalizedPointToModel(
        _ point: NormalizedPoint,
        space: ModelCoordinateSpace
    ) -> (Double, Double) {
        switch space {
        case .geminiYX1000:
            return (point.y * 1000.0, point.x * 1000.0)
        case .geminiXY1000, .qwen1000:
            return (point.x * 1000.0, point.y * 1000.0)
        case .qwenSmartResize(let width, let height),
             .claudePixels(let width, let height),
             .openAITiles(let width, let height):
            return (point.x * Double(max(1, width)), point.y * Double(max(1, height)))
        }
    }

    public static func normalizedRectToModel(
        _ rect: NormalizedRect,
        space: ModelCoordinateSpace
    ) -> (Double, Double, Double, Double) {
        let a = normalizedPointToModel(rect.origin, space: space)
        let b = normalizedPointToModel(.clamped(x: rect.maxX, y: rect.maxY), space: space)
        return (a.0, a.1, b.0, b.1)
    }

    /// Computes OpenAI classic high-detail tile scaling: fit inside 2048x2048, then scale short side to 768.
    public static func openAIHighDetailSize(for size: PixelSize) -> (scaled: PixelSize, tiles512: Int) {
        var w = Double(size.width)
        var h = Double(size.height)
        if max(w, h) > 2048.0 {
            let ratio = 2048.0 / max(w, h)
            w *= ratio
            h *= ratio
        }
        let shortSide = min(w, h)
        if shortSide > 768.0 {
            let ratio = 768.0 / shortSide
            w *= ratio
            h *= ratio
        }
        let sw = max(1, Int(w.rounded()))
        let sh = max(1, Int(h.rounded()))
        let tilesX = Int(ceil(Double(sw) / 512.0))
        let tilesY = Int(ceil(Double(sh) / 512.0))
        return (PixelSize(width: sw, height: sh)!, tilesX * tilesY)
    }

    /// Computes aspect-preserving scaled pixel size capped at `maxLongEdge`, optionally aligned to `align`.
    public static func scaledSize(for size: PixelSize, maxLongEdge: Int, align: Int = 1) -> PixelSize {
        let w = Double(size.width)
        let h = Double(size.height)
        let cap = max(16.0, Double(maxLongEdge))
        let ratio = min(1.0, cap / max(w, h))
        let step = max(1, align)
        var sw = max(step, Int((w * ratio).rounded()))
        var sh = max(step, Int((h * ratio).rounded()))
        if step > 1 {
            sw = max(step, ((sw + step / 2) / step) * step)
            sh = max(step, ((sh + step / 2) / step) * step)
        }
        return PixelSize(width: sw, height: sh)!
    }

    // MARK: - 8. Pass-2 ROI Crop <-> Full-Display Inverse Transform

    /// Builds a padded ROI crop centered on `target`, clamped strictly to `[0, 1] x [0, 1]`.
    public static func makeROICrop(
        around target: NormalizedRect,
        paddingFactor: Double = 3.0,
        minLogicalSize: CGSize = CGSize(width: 320, height: 320),
        envelope: CaptureEnvelope,
        marginX: Double = 0.0,
        marginY: Double = 0.0
    ) -> ROICropDescriptor {
        let minW = envelope.logicalFrameCG.width > 0 ? Double(minLogicalSize.width / envelope.logicalFrameCG.width) : 0.2
        let minH = envelope.logicalFrameCG.height > 0 ? Double(minLogicalSize.height / envelope.logicalFrameCG.height) : 0.2
        let paddedW = min(1.0, max(minW, target.width * max(1.0, paddingFactor)))
        let paddedH = min(1.0, max(minH, target.height * max(1.0, paddingFactor)))
        let center = target.center
        var x = center.x - paddedW / 2.0
        var y = center.y - paddedH / 2.0
        x = min(1.0 - paddedW, max(0.0, x))
        y = min(1.0 - paddedH, max(0.0, y))
        let sourceRect = NormalizedRect.clamped(x: x, y: y, width: paddedW, height: paddedH)
        let pxW = max(1, Int((sourceRect.width * Double(envelope.capturePixels.width)).rounded()))
        let pxH = max(1, Int((sourceRect.height * Double(envelope.capturePixels.height)).rounded()))
        return ROICropDescriptor(
            sourceRect: sourceRect,
            marginX: marginX,
            marginY: marginY,
            cropPixels: PixelSize(width: pxW, height: pxH)!
        )
    }

    /// Maps a point normalized inside a (possibly ruler-bordered) ROI crop back to full-display `[0, 1]`.
    public static func roiPointToDisplay(_ pointInCrop: NormalizedPoint, crop: ROICropDescriptor) -> NormalizedPoint {
        let contentW = max(1e-6, 1.0 - 2.0 * crop.marginX)
        let contentH = max(1e-6, 1.0 - 2.0 * crop.marginY)
        let uCrop = min(1.0, max(0.0, (pointInCrop.x - crop.marginX) / contentW))
        let vCrop = min(1.0, max(0.0, (pointInCrop.y - crop.marginY) / contentH))
        return .clamped(
            x: crop.sourceRect.x + uCrop * crop.sourceRect.width,
            y: crop.sourceRect.y + vCrop * crop.sourceRect.height
        )
    }

    public static func roiRectToDisplay(_ rectInCrop: NormalizedRect, crop: ROICropDescriptor) -> NormalizedRect {
        let p0 = roiPointToDisplay(rectInCrop.origin, crop: crop)
        let p1 = roiPointToDisplay(.clamped(x: rectInCrop.maxX, y: rectInCrop.maxY), crop: crop)
        return NormalizedRect.clamped(
            x: min(p0.x, p1.x),
            y: min(p0.y, p1.y),
            width: abs(p1.x - p0.x),
            height: abs(p1.y - p0.y)
        )
    }

    public static func roiModelPointToDisplay(
        first: Double,
        second: Double,
        space: ModelCoordinateSpace,
        crop: ROICropDescriptor
    ) -> NormalizedPoint {
        let cropPoint = modelPointToNormalized(first: first, second: second, space: space)
        return roiPointToDisplay(cropPoint, crop: crop)
    }

    public static func roiModelBoxToDisplay(
        _ box: (Double, Double, Double, Double),
        space: ModelCoordinateSpace,
        crop: ROICropDescriptor
    ) -> NormalizedRect {
        let cropBox = modelBoxToNormalized(box, space: space)
        return roiRectToDisplay(cropBox, crop: crop)
    }

    // MARK: - 9. Multi-Display Selection (Strictly by CGDirectDisplayID)

    /// Selects target display by focused window intersection area (preferred) or cursor location.
    public static func selectDisplayId(
        displays: [DisplayDescriptor],
        focusedWindowFrameCG: CGRect?,
        mouseLocationCG: CGPoint?,
        preferCursor: Bool = false
    ) -> CGDirectDisplayID? {
        guard !displays.isEmpty else { return nil }
        if preferCursor, let mouse = mouseLocationCG,
           let match = displays.first(where: { $0.logicalFrameCG.contains(mouse) }) {
            return match.displayId
        }
        if let window = focusedWindowFrameCG, !window.isEmpty {
            var bestId: CGDirectDisplayID?
            var bestArea: CGFloat = 0
            for d in displays {
                let inter = d.logicalFrameCG.intersection(window)
                guard !inter.isNull, !inter.isEmpty else { continue }
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestId = d.displayId
                }
            }
            if let bestId { return bestId }
        }
        if let mouse = mouseLocationCG,
           let match = displays.first(where: { $0.logicalFrameCG.contains(mouse) }) {
            return match.displayId
        }
        return displays.first(where: \.isPrimary)?.displayId ?? displays.first?.displayId
    }

    /// Reads current macOS display topology keyed strictly by `CGDirectDisplayID` (`NSScreenNumber`).
    @MainActor
    public static func liveDisplays() -> [DisplayDescriptor] {
        let mainId = CGMainDisplayID()
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[key] as? CGDirectDisplayID else { return nil }
            let cgBounds = CGDisplayBounds(id)
            let scale = Double(screen.backingScaleFactor)
            let mode = CGDisplayCopyDisplayMode(id)
            let pw = mode?.pixelWidth ?? Int((cgBounds.width * scale).rounded())
            let ph = mode?.pixelHeight ?? Int((cgBounds.height * scale).rounded())
            guard let pixels = PixelSize(width: max(1, pw), height: max(1, ph)) else { return nil }
            return DisplayDescriptor(
                displayId: id,
                logicalFrameCG: cgBounds,
                appKitFrame: screen.frame,
                capturePixels: pixels,
                backingScaleFactor: scale,
                isPrimary: id == mainId
            )
        }
    }

    /// Returns the `NSScreen` matching `displayId` strictly by `NSScreenNumber`, never by frame equality.
    @MainActor
    public static func screen(for displayId: CGDirectDisplayID) -> NSScreen? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return NSScreen.screens.first {
            ($0.deviceDescription[key] as? CGDirectDisplayID) == displayId
        }
    }
}
