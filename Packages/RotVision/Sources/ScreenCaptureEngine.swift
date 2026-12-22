import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import RotCore

/// Provider-matched resolution and encoding presets (120–450 KB vs v1's 18 MB JPEG).
public enum CaptureProviderPreset: String, Sendable, CaseIterable, Codable {
    case gemini
    case claude
    case claudeHiRes
    case openAI
    case driveBudget
    case localMLX

    public var maxLongEdge: Int {
        switch self {
        case .gemini: 1536
        case .claude: 1568
        case .claudeHiRes: 2576
        case .openAI: 2048
        case .driveBudget: 1280
        case .localMLX: 1280
        }
    }

    public var jpegQuality: Double {
        switch self {
        case .gemini: 0.82
        case .claude, .claudeHiRes, .openAI: 0.84
        case .driveBudget: 0.78
        case .localMLX: 0.85
        }
    }

    public var gridAlign: Int {
        switch self {
        case .localMLX: 28
        default: 1
        }
    }

    public func targetSize(for source: PixelSize) -> PixelSize {
        switch self {
        case .openAI:
            CoordinateMapper.openAIHighDetailSize(for: source).scaled
        default:
            CoordinateMapper.scaledSize(for: source, maxLongEdge: maxLongEdge, align: gridAlign)
        }
    }
}

/// Metadata for a front or visible window from CoreGraphics.
public struct WindowMetadata: Sendable, Equatable, Codable {
    public let windowId: CGWindowID
    public let ownerPid: pid_t
    public let bundleId: String?
    public let title: String?
    public let titleHash: Int?
    public let layer: Int
    public let frameCG: CGRect
    public let isOnScreen: Bool

    public init(
        windowId: CGWindowID,
        ownerPid: pid_t,
        bundleId: String? = nil,
        title: String? = nil,
        layer: Int = 0,
        frameCG: CGRect,
        isOnScreen: Bool = true
    ) {
        self.windowId = windowId
        self.ownerPid = ownerPid
        self.bundleId = bundleId
        self.title = title
        self.titleHash = title.map(Self.stableHash)
        self.layer = layer
        self.frameCG = frameCG
        self.isOnScreen = isOnScreen
    }

    /// FNV-1a 64-bit hash so title hashes are deterministic across process launches.
    public static func stableHash(_ text: String) -> Int {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Int(truncatingIfNeeded: hash)
    }
}

/// Compact 32x18 tiled luminance signature computed directly from a `CGImage` (no JPEG hop).
public struct FrameDiffSignature: Sendable, Equatable {
    public static let width = 32
    public static let height = 18
    public let luma: [UInt8]

    public init?(image: CGImage) {
        let w = Self.width
        let h = Self.height
        var buffer = [UInt8](repeating: 0, count: w * h)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        self.luma = buffer
    }

    /// Exposed for unit testing with synthetic luminance arrays.
    public init(luma: [UInt8]) {
        self.luma = luma
    }

    public func changedTileFraction(comparedTo other: FrameDiffSignature, threshold: Int = 14) -> Double {
        guard luma.count == other.luma.count, !luma.isEmpty else { return 1.0 }
        var changed = 0
        for i in luma.indices where abs(Int(luma[i]) - Int(other.luma[i])) > threshold {
            changed += 1
        }
        return Double(changed) / Double(luma.count)
    }

    public func isEquivalent(
        to other: FrameDiffSignature,
        threshold: Int = 14,
        maxChangedFraction: Double = 0.015
    ) -> Bool {
        changedTileFraction(comparedTo: other, threshold: threshold) <= maxChangedFraction
    }
}

/// Covers password fields and sensitive windows in memory, before a picture is used for anything.
public enum PrivacyRedactor {
    public static let defaultBlockedBundleIds = ScreenSource.blockedBundles

    public static func isWindowBlocked(
        bundleId: String?,
        title: String? = nil,
        blockedBundleIds: Set<String> = defaultBlockedBundleIds,
        blockedTitlePatterns: [String] = []
    ) -> Bool {
        if let bundleId {
            let loweredBundle = bundleId.lowercased()
            if blockedBundleIds.contains(where: { $0.lowercased() == loweredBundle }) { return true }
        }
        if let title, !blockedTitlePatterns.isEmpty {
            let lowered = title.lowercased()
            if blockedTitlePatterns.contains(where: { lowered.contains($0.lowercased()) }) {
                return true
            }
        }
        return false
    }

    /// Paints over areas given in global screen points. Returns nil if that fails, so an uncovered picture is never used.
    public static func cover(_ image: CGImage, areas: [CGPath], displayFrameCG display: CGRect) -> CGImage? {
        guard display.width > 0, display.height > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.setFillColor(red: 0.14, green: 0.14, blue: 0.16, alpha: 1)
        let sx = CGFloat(image.width) / display.width, sy = CGFloat(image.height) / display.height
        // Screen points run down from the top. CGContext measures up from the bottom.
        var flip = CGAffineTransform(a: sx, b: 0, c: 0, d: -sy, tx: -display.minX * sx, ty: display.maxY * sy)
        for area in areas {
            guard let path = area.copy(using: &flip) else { return nil }
            ctx.addPath(path)
            ctx.fillPath()
        }
        return ctx.makeImage()
    }
}

/// Pure CoreGraphics resize & ImageIO JPEG/PNG encoders (zero NSBitmapImageRep overhead).
public enum ImageEncoding {
    public static func resize(_ image: CGImage, to size: PixelSize) -> CGImage? {
        if image.width == size.width && image.height == size.height { return image }
        guard let ctx = CGContext(
            data: nil,
            width: size.width,
            height: size.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return ctx.makeImage()
    }

    public static func encodeJPEG(_ image: CGImage, quality: Double = 0.82) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        let opts: CFDictionary = [
            kCGImageDestinationLossyCompressionQuality: min(1.0, max(0.1, quality))
        ] as CFDictionary
        CGImageDestinationAddImage(dest, image, opts)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    public static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Downscales a CGImage into a compact grayscale `CVPixelBuffer` for Vision tracking (zero JPEG hop).
    public static func makeGrayscalePixelBuffer(from image: CGImage, maxEdge: Int = 640) -> CVPixelBuffer? {
        let size = CoordinateMapper.scaledSize(
            for: PixelSize(width: image.width, height: image.height)!,
            maxLongEdge: maxEdge
        )
        var pb: CVPixelBuffer?
        let attrs: CFDictionary = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ] as CFDictionary
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            size.width,
            size.height,
            kCVPixelFormatType_OneComponent8,
            attrs,
            &pb
        )
        guard status == kCVReturnSuccess, let buffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(buffer)
        guard let ctx = CGContext(
            data: base,
            width: size.width,
            height: size.height,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return buffer
    }
}

/// Retained single-shot capture held strictly in RAM (capped at 2 master frames, zero disk writes).
public struct MasterCaptureRecord: Sendable {
    public let envelope: CaptureEnvelope
    public let image: CGImage
    public let signature: FrameDiffSignature?
    public let redacted: Bool
    public let windowMetadata: WindowMetadata?
    public let frameUnchanged: Bool
    /// Every window at that moment. Nil in tests that make a picture by hand.
    public let plan: ScreenPlan?

    /// The window seen at a point of the picture, or nil on the desktop, the Dock and the menu bar.
    public func window(at point: NormalizedPoint) -> WindowMetadata? {
        guard let plan else { return windowMetadata }
        let area = envelope.logicalFrameCG
        return plan.window(at: CGPoint(x: area.minX + point.x * area.width, y: area.minY + point.y * area.height))
    }

    public init(envelope: CaptureEnvelope, image: CGImage, signature: FrameDiffSignature?, redacted: Bool,
                windowMetadata: WindowMetadata?, frameUnchanged: Bool, plan: ScreenPlan? = nil) {
        self.envelope = envelope
        self.image = image
        self.signature = signature
        self.redacted = redacted
        self.windowMetadata = windowMetadata
        self.frameUnchanged = frameUnchanged
        self.plan = plan
    }
}

/// Maps `SCStreamError` / capture errors to clean user-facing `AppError` values.
public enum CaptureErrorMapper {
    public static func map(_ error: Error) -> AppError {
        if let appError = error as? AppError { return appError }
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain,
           nsError.code == SCStreamError.Code.userDeclined.rawValue {
            return AppError(
                code: .permissionDenied,
                userMessage: "macOS blocked Screen Recording for Rot. Enable it in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen Rot.",
                technicalDetail: "SCStreamError.userDeclined (\(nsError.code))",
                retryable: false,
                suggestedAction: "Open Screen & System Audio Recording settings"
            )
        }
        return AppError(
            code: .captureFailed,
            userMessage: "Could not capture the selected display.",
            technicalDetail: "\(nsError.domain) (\(nsError.code)): \(nsError.localizedDescription)",
            retryable: true
        )
    }
}

/// What one look will show, decided before any pixels are read.
public struct ScreenView: Sendable {
    public let plan: ScreenPlan
    /// The app window the question is about. Nil on the desktop.
    public let front: WindowMetadata?
    public let bundleId: String?
    /// Left out of the picture and painted over.
    public let hidden: [WindowMetadata]
    /// Password fields, cut to the part that shows. A CGPath never changes once made, so sharing it is safe.
    nonisolated(unsafe) public let secure: [CGPath]

    public init(plan: ScreenPlan, front: WindowMetadata?, bundleId: String?, hidden: [WindowMetadata], secure: [CGPath]) {
        self.plan = plan
        self.front = front
        self.bundleId = bundleId
        self.hidden = hidden
        self.secure = secure
    }
}

/// Captures a whole display without Rot's own windows and without anything the plan hides.
public actor ScreenCaptureEngine {
    public typealias BlocklistCheck = @Sendable (String) async -> Bool
    private var generation = UUID()
    private var masterHistory: [CGDirectDisplayID: MasterCaptureRecord] = [:]
    private var displayOrder: [CGDirectDisplayID] = []

    public let ownBundleIds: Set<String>
    private let maxRetainedMasters = 2
    private let blocklistCheck: BlocklistCheck

    public init(
        ownBundleIds: Set<String> = ["io.github.agamveerkhurana.rot", "io.github.agamveerkhurana.rot.client"],
        blocklistCheck: @escaping BlocklistCheck = { PrivacyRedactor.defaultBlockedBundleIds.contains($0) }
    ) {
        self.ownBundleIds = ownBundleIds
        self.blocklistCheck = blocklistCheck
    }

    static let paused = paused("The window changed while Rot was looking at it.")

    /// `reason` is shown to the user and logged, so it never names a window, page or app.
    static func paused(_ reason: String) -> AppError {
        AppError(code: .privacyBlocked, userMessage: "Screen paused. " + reason)
    }

    static let typingPassword = "macOS secure input is on, which happens while a password is being typed."

    /// Asks the blocklist about each app once.
    func blockedBundles(in windows: [WindowMetadata]) async -> Set<String> {
        var blocked = Set<String>()
        for bundle in Set(windows.compactMap(\.bundleId)) where !ownBundleIds.contains(bundle) {
            if PrivacyRedactor.isWindowBlocked(bundleId: bundle) { blocked.insert(bundle.lowercased()); continue }
            if await blocklistCheck(bundle) { blocked.insert(bundle.lowercased()) }
        }
        return blocked
    }

    /// Whether the picture still shows what is on screen. A new title or a moved background window does not matter.
    /// A different front window, or one that changed size, does.
    public func stillCurrent(_ envelope: CaptureEnvelope) -> Bool {
        guard !IsSecureEventInputEnabled(), CGDisplayBounds(envelope.displayId) == envelope.logicalFrameCG,
              let mode = CGDisplayCopyDisplayMode(envelope.displayId),
              mode.pixelWidth == envelope.capturePixels.width, mode.pixelHeight == envelope.capturePixels.height else { return false }
        guard let id = envelope.windowId else { return true }
        let now = Self.windows(on: envelope.displayId)
        guard let place = now.firstIndex(where: { $0.windowId == id }) else { return false }
        guard let record = masterHistory[envelope.displayId], record.envelope == envelope, let before = record.windowMetadata,
              let all = record.plan?.all, let old = all.firstIndex(where: { $0.windowId == id }) else { return true }
        // The app's own toolbars and panels were already above it. Anything else of that size is another window.
        let known = Set(all[..<old].map(\.windowId)), window = now[place]
        let covered = now[..<place].contains {
            $0.ownerPid == window.ownerPid && $0.layer == 0 && !known.contains($0.windowId)
                && $0.frameCG.width >= window.frameCG.width * 0.9 && $0.frameCG.height >= window.frameCG.height * 0.9
        }
        return !covered && abs(window.frameCG.width - before.frameCG.width) <= 2 && abs(window.frameCG.height - before.frameCG.height) <= 2
    }

    /// Evicts retained master frames from RAM (call on sleep, lock, or privacy mode switch).
    public func clearMasters() {
        generation = UUID()
        masterHistory.removeAll()
        displayOrder.removeAll()
    }

    public func latestMaster(for displayId: CGDirectDisplayID) -> MasterCaptureRecord? {
        masterHistory[displayId]
    }

    /// Captures one full-resolution picture of `displayId`. With `keep` off, the picture is only compared on this Mac.
    public func captureMaster(displayId: CGDirectDisplayID, view: ScreenView, keep: Bool = true) async throws -> MasterCaptureRecord {
        let start = generation
        guard !IsSecureEventInputEnabled() else { throw Self.paused(Self.typingPassword) }
        let excluded = Set((view.hidden + view.plan.unseen).map(\.windowId))
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch { throw CaptureErrorMapper.map(error) }
        guard let display = content.displays.first(where: { $0.displayID == displayId }) else { throw Self.paused }
        let hiddenBundles = await blockedBundles(in: Self.windows(on: displayId))
        func mustLeaveOut(_ window: SCWindow) -> Bool {
            let app = window.owningApplication
            return excluded.contains(window.windowID) || app?.processID == getpid()
                || app.map { ownBundleIds.contains($0.bundleIdentifier) || hiddenBundles.contains($0.bundleIdentifier.lowercased()) } ?? false
        }
        let filter = SCContentFilter(display: display, excludingWindows: content.windows.filter(mustLeaveOut))
        if #available(macOS 14.2, *) { filter.includeMenuBar = true }
        let cgBounds = CGDisplayBounds(display.displayID)
        let scale = Self.backingScale(for: display.displayID, fallbackWidth: display.width, logicalWidth: cgBounds.width)
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let capW = mode?.pixelWidth ?? Int((cgBounds.width * scale).rounded())
        let capH = mode?.pixelHeight ?? Int((cgBounds.height * scale).rounded())
        guard capW > 0, capH > 0, capW * capH <= 40_000_000 else {
            throw AppError(
                code: .captureFailed,
                userMessage: "Display resolution exceeds capture limit.",
                technicalDetail: "\(capW)x\(capH)"
            )
        }

        let config = SCStreamConfiguration()
        config.width = capW
        config.height = capH
        config.showsCursor = false

        guard generation == start, !Task.isCancelled, !IsSecureEventInputEnabled() else { throw Self.paused }
        let rawImage: CGImage
        do {
            rawImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch { throw CaptureErrorMapper.map(error) }
        // Anything that appeared after the plan was made has not been checked, so it must not be in the picture.
        let now = Self.windows(on: displayId), planned = Set(view.plan.all.map(\.windowId))
        let unchecked = now.contains { window in
            guard !planned.contains(window.windowId), window.ownerPid != getpid(),
                  !(window.bundleId.map(ownBundleIds.contains) ?? false) else { return false }
            return window.layer == 0 || PrivacyRedactor.isWindowBlocked(bundleId: window.bundleId)
        }
        guard generation == start, !Task.isCancelled, !IsSecureEventInputEnabled(), !unchecked,
              view.front == nil || now.contains(where: { $0.windowId == view.front?.windowId && $0.frameCG == view.front?.frameCG }),
              CGDisplayBounds(displayId) == cgBounds else { throw Self.paused }

        let areas = view.hidden.map(view.plan.showing) + view.secure
        guard let finalImage = areas.isEmpty ? rawImage : PrivacyRedactor.cover(rawImage, areas: areas, displayFrameCG: cgBounds) else { throw Self.paused }
        let redacted = !areas.isEmpty
        let windowMeta = view.front
        let signature = FrameDiffSignature(image: finalImage)
        let previous = masterHistory[displayId]
        let unchanged = (
            previous?.windowMetadata?.windowId == windowMeta?.windowId &&
            previous?.windowMetadata?.titleHash == windowMeta?.titleHash &&
            previous?.redacted == redacted &&
            previous?.signature != nil &&
            signature != nil &&
            previous!.signature!.isEquivalent(to: signature!)
        )

        let actualSize = PixelSize(width: finalImage.width, height: finalImage.height)!
        let envelope = CaptureEnvelope(
            displayId: display.displayID,
            logicalFrameCG: cgBounds,
            capturePixels: actualSize,
            backingScaleFactor: scale,
            windowId: windowMeta?.windowId,
            windowTitleHash: windowMeta?.titleHash,
            bundleId: view.bundleId,
            capturedAt: Date()
        )
        let record = MasterCaptureRecord(
            envelope: envelope,
            image: finalImage,
            signature: signature,
            redacted: redacted,
            windowMetadata: windowMeta,
            frameUnchanged: unchanged,
            plan: view.plan
        )
        if keep { storeMaster(record, for: displayId) }
        return record
    }

    /// Encodes a provider-scaled JPEG from a master `CGImage` without recapturing.
    public static func encodeForProvider(_ image: CGImage, preset: CaptureProviderPreset) -> (Data, PixelSize)? {
        guard let src = PixelSize(width: image.width, height: image.height) else { return nil }
        let target = preset.targetSize(for: src)
        guard let scaled = ImageEncoding.resize(image, to: target),
              let jpeg = ImageEncoding.encodeJPEG(scaled, quality: preset.jpegQuality) else {
            return nil
        }
        return (jpeg, target)
    }

    private func storeMaster(_ record: MasterCaptureRecord, for displayId: CGDirectDisplayID) {
        masterHistory[displayId] = record
        displayOrder.removeAll { $0 == displayId }
        displayOrder.append(displayId)
        while displayOrder.count > maxRetainedMasters {
            let evicted = displayOrder.removeFirst()
            masterHistory.removeValue(forKey: evicted)
        }
    }

    private static func backingScale(for displayId: CGDirectDisplayID, fallbackWidth: Int, logicalWidth: CGFloat) -> Double {
        if let mode = CGDisplayCopyDisplayMode(displayId), logicalWidth > 0 {
            return max(1.0, Double(mode.pixelWidth) / Double(logicalWidth))
        }
        if logicalWidth > 0 {
            return max(1.0, Double(fallbackWidth) / Double(logicalWidth))
        }
        return 1.0
    }

    /// Queries the current CG frame of a specific `CGWindowID` without capturing any pixels (<1 ms).
    public static func windowMetadata(for windowId: CGWindowID) -> WindowMetadata? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]],
              let item = list.first,
              let pid = item[kCGWindowOwnerPID as String] as? pid_t,
              let rawBounds = item[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: rawBounds) else {
            return nil
        }
        let layer = item[kCGWindowLayer as String] as? Int ?? 0
        let onScreen = item[kCGWindowIsOnscreen as String] as? Bool ?? false
        let bundleId = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        let title = item[kCGWindowName as String] as? String
        return WindowMetadata(
            windowId: windowId,
            ownerPid: pid,
            bundleId: bundleId,
            title: title,
            layer: layer,
            frameCG: rect,
            isOnScreen: onScreen
        )
    }
}
