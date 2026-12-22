import AppKit
import CoreGraphics
import Foundation
import Vision
import RotCore

/// One recognized text observation in display-normalized [0, 1] top-left coordinates.
public struct OCRToken: Sendable, Equatable {
    public let text: String
    public let rect: RotCore.NormalizedRect
    public let confidence: Float
    public var votes: Int
    public let origin: String

    public init(text: String, rect: RotCore.NormalizedRect, confidence: Float, votes: Int = 1, origin: String = "vision") {
        self.text = text
        self.rect = rect
        self.confidence = confidence
        self.votes = max(1, votes)
        self.origin = origin
    }
}

public enum VisionWarmupState: Sendable, Equatable {
    case idle
    case warming
    case ready
    case failed(String)
}

/// Spatial IoU & text-similarity deduplicator (replaces v1's exact-`CGRect` equality & `0.008` bug).
public enum SpatialDeduplicator {
    public static func iou(_ a: RotCore.NormalizedRect, _ b: RotCore.NormalizedRect) -> Double {
        let x1 = max(a.x, b.x)
        let y1 = max(a.y, b.y)
        let x2 = min(a.maxX, b.maxX)
        let y2 = min(a.maxY, b.maxY)
        guard x2 > x1, y2 > y1 else { return 0.0 }
        let inter = (x2 - x1) * (y2 - y1)
        let union = a.width * a.height + b.width * b.height - inter
        guard union > 0 else { return 0.0 }
        return inter / union
    }

    public static func levenshtein(_ a: String, _ b: String) -> Int {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }
        var prev = Array(0...rhs.count)
        var curr = [Int](repeating: 0, count: rhs.count + 1)
        for i in 1...lhs.count {
            curr[0] = i
            for j in 1...rhs.count {
                let cost = lhs[i - 1] == rhs[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[rhs.count]
    }

    /// Merges AX and OCR observations when `IoU >= iouThreshold` and normalized text matches within edit distance 1.
    /// Always preserves AX geometry as canonical while recording genuine OCR vote counts.
    public static func merge(
        axItems: [AXElementSnapshot],
        ocrItems: [OCRToken],
        iouThreshold: Double = 0.55
    ) -> [GroundCandidate] {
        var result: [GroundCandidate] = []
        var ocrVotes: [Int] = []
        var normLabels: [String] = []

        for elem in axItems where !elem.isSecureField && !elem.label.isEmpty {
            result.append(GroundCandidate(
                id: elem.id,
                label: elem.label,
                point: elem.rectNorm.center,
                rect: elem.rectNorm,
                confidence: 0.96,
                source: "accessibility"
            ))
            ocrVotes.append(0)
            normLabels.append(AXLabelMatcher.normalize(elem.label))
        }

        for token in ocrItems where !token.text.isEmpty {
            let norm = AXLabelMatcher.normalize(token.text)
            guard !norm.isEmpty else { continue }
            var matchedIndex: Int?
            for idx in result.indices {
                guard let existingRect = result[idx].rect else { continue }
                if iou(existingRect, token.rect) >= iouThreshold {
                    let existingNorm = normLabels[idx]
                    if existingNorm == norm || (min(existingNorm.count, norm.count) >= 4 && levenshtein(existingNorm, norm) <= 1) {
                        matchedIndex = idx
                        break
                    }
                }
            }
            if let idx = matchedIndex {
                ocrVotes[idx] = min(5, ocrVotes[idx] + token.votes)
                // Boost slightly when AX and Vision independently agree.
                let existing = result[idx]
                let boosted = min(0.99, max(existing.confidence, Double(token.confidence)) + 0.02)
                result[idx] = GroundCandidate(
                    id: existing.id,
                    label: existing.label,
                    point: existing.point,
                    rect: existing.rect,
                    confidence: boosted,
                    source: existing.source == "accessibility" ? "ax+vision" : "vision"
                )
            } else {
                result.append(GroundCandidate(
                    label: token.text,
                    point: token.rect.center,
                    rect: token.rect,
                    confidence: Double(token.confidence),
                    source: "vision"
                ))
                ocrVotes.append(token.votes)
                normLabels.append(norm)
            }
        }
        return result
    }
}

/// Renders Set-of-Mark numbered badges, outer-margin coordinate rulers, and lossless Retina ROI crops.
public enum OverlayAnnotator {
    /// Crops directly from the full-resolution master `CGImage` and optionally scales down only if > `maxLongEdge`.
    public static func cropROI(
        from masterImage: CGImage,
        rect: RotCore.NormalizedRect,
        maxLongEdge: Int = 1568
    ) -> CGImage? {
        let imgW = Double(masterImage.width)
        let imgH = Double(masterImage.height)
        let x = max(0, Int((rect.x * imgW).rounded(.down)))
        let y = max(0, Int((rect.y * imgH).rounded(.down)))
        let maxW = masterImage.width - x
        let maxH = masterImage.height - y
        let w = min(maxW, max(1, Int((rect.width * imgW).rounded(.up))))
        let h = min(maxH, max(1, Int((rect.height * imgH).rounded(.up))))
        // CGImage.cropping uses top-left origin.
        guard let cropped = masterImage.cropping(to: CGRect(x: x, y: y, width: w, height: h)) else {
            return nil
        }
        guard max(cropped.width, cropped.height) > maxLongEdge else { return cropped }
        let target = CoordinateMapper.scaledSize(
            for: PixelSize(width: cropped.width, height: cropped.height)!,
            maxLongEdge: maxLongEdge
        )
        return ImageEncoding.resize(cropped, to: target)
    }

    /// Wraps an ROI crop in a subtle outer margin border carrying `0..1000` coordinate ticks.
    /// ZERO pixels inside the original crop are occluded.
    public static func renderRulerBorder(
        image: CGImage,
        sourceRect: RotCore.NormalizedRect,
        marginFraction: Double = 0.06,
        ticks: [Int] = [0, 200, 400, 600, 800, 1000]
    ) -> (image: CGImage, descriptor: ROICropDescriptor)? {
        let mf = min(0.15, max(0.03, marginFraction))
        let innerW = image.width
        let innerH = image.height
        let totalW = Int((Double(innerW) / (1.0 - 2.0 * mf)).rounded())
        let totalH = Int((Double(innerH) / (1.0 - 2.0 * mf)).rounded())
        let padX = max(2, (totalW - innerW) / 2)
        let padY = max(2, (totalH - innerH) / 2)
        let actualW = innerW + 2 * padX
        let actualH = innerH + 2 * padY
        let actualMarginX = Double(padX) / Double(actualW)
        let actualMarginY = Double(padY) / Double(actualH)

        guard let ctx = CGContext(
            data: nil,
            width: actualW,
            height: actualH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // Dark neutral outer frame for crisp legible ticks without distracting contrast.
        ctx.setFillColor(red: 0.10, green: 0.11, blue: 0.14, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: actualW, height: actualH))
        ctx.draw(image, in: CGRect(x: padX, y: padY, width: innerW, height: innerH))

        // Crisp 1px border around the untouched crop region.
        ctx.setStrokeColor(red: 0.45, green: 0.85, blue: 1.0, alpha: 0.75)
        ctx.setLineWidth(1.5)
        ctx.stroke(CGRect(x: padX, y: padY, width: innerW, height: innerH))

        let fontSize = max(9.0, min(14.0, CGFloat(min(padX, padY)) * 0.45))
        let font = CTFontCreateWithName("SFMono-Medium" as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(red: 0.88, green: 0.94, blue: 1.0, alpha: 0.95)
        ]

        ctx.setStrokeColor(red: 0.88, green: 0.94, blue: 1.0, alpha: 0.85)
        ctx.setLineWidth(1.0)
        let tickLen = max(4.0, CGFloat(min(padX, padY)) * 0.28)

        for value in ticks {
            let t = CGFloat(value) / 1000.0
            let xPos = CGFloat(padX) + t * CGFloat(innerW)
            // Top ticks & labels (remember CGContext Y=0 is bottom, so top edge is actualH - padY).
            ctx.move(to: CGPoint(x: xPos, y: CGFloat(actualH - padY)))
            ctx.addLine(to: CGPoint(x: xPos, y: CGFloat(actualH - padY) + tickLen))
            ctx.strokePath()
            drawText("\(value)", at: CGPoint(x: xPos, y: CGFloat(actualH - padY) + tickLen + 2), centeredX: true, topAlign: false, attrs: attrs, in: ctx)

            // Left ticks & labels (Y=0 top in logical space -> Y=actualH-padY in CGContext).
            let yPos = CGFloat(actualH - padY) - t * CGFloat(innerH)
            ctx.move(to: CGPoint(x: CGFloat(padX) - tickLen, y: yPos))
            ctx.addLine(to: CGPoint(x: CGFloat(padX), y: yPos))
            ctx.strokePath()
            drawText("\(value)", at: CGPoint(x: max(2, CGFloat(padX) - tickLen - 2), y: yPos), rightAlign: true, centeredY: true, attrs: attrs, in: ctx)
        }

        guard let out = ctx.makeImage() else { return nil }
        let desc = ROICropDescriptor(
            sourceRect: sourceRect,
            marginX: actualMarginX,
            marginY: actualMarginY,
            cropPixels: PixelSize(width: innerW, height: innerH)!
        )
        return (out, desc)
    }

    /// Renders compact Set-of-Mark numbered pill tags `[1]..[N]` onto a copy of `image` for Tier 2 VLM queries.
    /// Returns the tagged image and a `[refId: GroundCandidate]` lookup map.
    public static func renderSetOfMark(
        image: CGImage,
        candidates: [GroundCandidate],
        maxMarks: Int = 40
    ) -> (image: CGImage, lookup: [Int: GroundCandidate])? {
        let imgW = image.width
        let imgH = image.height
        guard let ctx = CGContext(
            data: nil,
            width: imgW,
            height: imgH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: imgW, height: imgH))
        let fontSize = max(11.0, min(18.0, CGFloat(max(imgW, imgH)) / 95.0))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)

        var lookup: [Int: GroundCandidate] = [:]
        for (idx, candidate) in candidates.prefix(maxMarks).enumerated() {
            let refId = idx + 1
            lookup[refId] = candidate

            let boxNorm = candidate.rect ?? RotCore.NormalizedRect.clamped(
                x: max(0, candidate.point.x - 0.015),
                y: max(0, candidate.point.y - 0.015),
                width: 0.03,
                height: 0.03
            )
            // Subtle outline around element.
            let bx = CGFloat(boxNorm.x) * CGFloat(imgW)
            let bw = max(4.0, CGFloat(boxNorm.width) * CGFloat(imgW))
            let bh = max(4.0, CGFloat(boxNorm.height) * CGFloat(imgH))
            let by = CGFloat(1.0 - boxNorm.maxY) * CGFloat(imgH)

            ctx.setStrokeColor(red: 1.0, green: 0.38, blue: 0.14, alpha: 0.85)
            ctx.setLineWidth(1.5)
            ctx.stroke(CGRect(x: bx, y: by, width: bw, height: bh))

            // Number badge clamped strictly within image bounds.
            let label = "\(refId)"
            let badgeW = max(fontSize * 1.35, fontSize * CGFloat(label.count) * 0.72 + 8)
            let badgeH = fontSize * 1.3
            let pillX = min(CGFloat(imgW) - badgeW - 1, max(1, bx))
            let pillY = min(CGFloat(imgH) - badgeH - 1, max(1, by + bh - badgeH))
            let pill = CGRect(x: pillX, y: pillY, width: badgeW, height: badgeH)

            let path = CGPath(roundedRect: pill, cornerWidth: 4, cornerHeight: 4, transform: nil)
            ctx.setFillColor(red: 0.92, green: 0.25, blue: 0.12, alpha: 0.92)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.95)
            ctx.setLineWidth(1.0)
            ctx.addPath(path)
            ctx.strokePath()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            ]
            drawText(label, at: CGPoint(x: pill.midX, y: pill.midY), centeredX: true, centeredY: true, attrs: attrs, in: ctx)
        }
        guard let out = ctx.makeImage() else { return nil }
        return (out, lookup)
    }

    private static func drawText(
        _ string: String,
        at point: CGPoint,
        centeredX: Bool = false,
        rightAlign: Bool = false,
        centeredY: Bool = false,
        topAlign: Bool = false,
        attrs: [NSAttributedString.Key: Any],
        in ctx: CGContext
    ) {
        let attr = NSAttributedString(string: string, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attr)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        var x = point.x
        var y = point.y
        if centeredX { x -= bounds.width / 2.0 }
        else if rightAlign { x -= bounds.width }
        if centeredY { y -= bounds.height / 2.0 }
        else if topAlign { y -= bounds.height }
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x - bounds.minX, y: y - bounds.minY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

/// Resumes a continuation with the first result it is given and ignores the rest.
private final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func give(_ result: Result<Value, Error>) {
        let waiting = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
    }
}

/// Thread-safe handle allowing async timeout/cancellation to call `VNRequest.cancel()` immediately.
private final class ActiveOCRRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: VNRecognizeTextRequest?
    private var cancelled = false

    func install(_ req: VNRecognizeTextRequest) {
        lock.lock()
        request = req
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { req.cancel() }
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let req = request
        lock.unlock()
        req?.cancel()
    }
}

/// Tier 1 fast cancellable Vision OCR engine (<150 ms warm).
/// - Prewarm runs on a separate `.utility` queue and NEVER blocks user requests via a shared semaphore.
/// - Calls `VNRecognizeTextRequest.cancel()` on timeout or task cancellation.
/// - Pins `VNRecognizeTextRequestRevision3` with adaptive confidence thresholds.
public actor VisionOCREngine {
    public private(set) var warmupState: VisionWarmupState = .idle
    private var activeRequests: [UUID: ActiveOCRRequestBox] = [:]
    private let maxConcurrentRequests: Int
    private let defaultTimeoutSeconds: TimeInterval
    private let maxFullScreenEdge: Int

    public init(
        maxConcurrentRequests: Int = 2,
        defaultTimeoutSeconds: TimeInterval = 2.5,
        maxFullScreenEdge: Int = 2048
    ) {
        self.maxConcurrentRequests = max(1, maxConcurrentRequests)
        self.defaultTimeoutSeconds = max(0.3, defaultTimeoutSeconds)
        self.maxFullScreenEdge = max(512, maxFullScreenEdge)
    }

    /// Starts non-blocking background Vision model warmup without holding any request semaphore.
    public func prewarm() {
        guard warmupState == .idle else { return }
        warmupState = .warming
        Task.detached(priority: .utility) { [weak self] in
            let image = Self.makeWarmupImage()
            guard let image else {
                await self?.finishWarmup(.failed("Could not create warmup image"))
                return
            }
            do {
                // Same options as a real read, so everything a real read needs gets loaded.
                _ = try Self.performOCR(on: image, isROICrop: false, languages: ["en-US"], accurate: true, box: ActiveOCRRequestBox())
                await self?.finishWarmup(.ready)
            } catch {
                await self?.finishWarmup(.failed(error.localizedDescription))
            }
        }
    }

    private func finishWarmup(_ state: VisionWarmupState) {
        warmupState = state
    }

    /// Cancels an in-flight OCR pass immediately via `VNRequest.cancel()`.
    public func cancel(id: UUID) {
        activeRequests.removeValue(forKey: id)?.cancel()
    }

    public func cancelAll() {
        for box in activeRequests.values { box.cancel() }
        activeRequests.removeAll()
    }

    /// Recognizes text on `image` with true cancellation and adaptive confidence thresholds.
    /// Set `isROICrop = true` to preserve full native resolution and disable language correction for code/numbers.
    public func recognize(
        in image: CGImage,
        isROICrop: Bool = false,
        languages: [String] = ["en-US"],
        timeoutSeconds: TimeInterval? = nil,
        requestId: UUID = UUID()
    ) async throws -> [OCRToken] {
        // While the accurate reader loads, macOS can hold up the fast one too. Do not make a question wait for that.
        let usual = isROICrop ? 0.8 : defaultTimeoutSeconds
        let timeout = timeoutSeconds ?? (warmupState == .warming ? min(usual, 0.6) : usual)
        guard timeout.isFinite, timeout > 0 else {
            throw AppError(code: .timeout, userMessage: "Screen text recognition timed out.", retryable: true)
        }
        // Bound concurrent requests by cancelling oldest if saturated.
        if activeRequests.count >= maxConcurrentRequests, let oldestKey = activeRequests.keys.first {
            activeRequests.removeValue(forKey: oldestKey)?.cancel()
        }

        let box = ActiveOCRRequestBox()
        activeRequests[requestId] = box
        defer { activeRequests.removeValue(forKey: requestId) }

        let targetImage: CGImage
        if !isROICrop, max(image.width, image.height) > maxFullScreenEdge,
           let src = PixelSize(width: image.width, height: image.height) {
            let scaled = CoordinateMapper.scaledSize(for: src, maxLongEdge: maxFullScreenEdge)
            targetImage = ImageEncoding.resize(image, to: scaled) ?? image
        } else {
            targetImage = image
        }

        // The accurate reader can take many seconds to load, and on some Macs macOS fails to load it at all.
        // Until the warm-up has proved it works, use the fast reader, which answers in about 30 ms.
        let accurate = warmupState == .ready
        return try await withTaskCancellationHandler {
            // Vision blocks its thread and ignores cancellation while it loads its model, so a task group would wait
            // for it however long that took. Here whichever finishes first answers and nobody waits for the other.
            try await withCheckedThrowingContinuation { continuation in
                let answer = FirstAnswer(continuation)
                DispatchQueue.global(qos: .userInitiated).async {
                    answer.give(Result {
                        do {
                            return try Self.performOCR(on: targetImage, isROICrop: isROICrop, languages: languages,
                                                       accurate: accurate, box: box)
                        } catch where accurate && !box.isCancelled {
                            return try Self.performOCR(on: targetImage, isROICrop: isROICrop, languages: languages,
                                                       accurate: false, box: box)
                        }
                    })
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                    box.cancel()
                    answer.give(.failure(AppError(
                        code: .timeout,
                        userMessage: "Screen text recognition timed out.",
                        technicalDetail: "Vision OCR exceeded \(timeout)s",
                        retryable: true
                    )))
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// Relevance-sorts OCR tokens for compact LLM prompts instead of arbitrary `.prefix(200)`.
    public static func selectTopTokens(
        _ tokens: [OCRToken],
        cursor: RotCore.NormalizedPoint? = nil,
        query: String = "",
        limit: Int = 250
    ) -> [OCRToken] {
        let queryTerms = Set(AXLabelMatcher.normalize(query).split(separator: " ").map(String.init))
        let scored = tokens.map { token -> (OCRToken, Double) in
            var score = Double(token.confidence) * 0.4
            let norm = AXLabelMatcher.normalize(token.text)
            if !queryTerms.isEmpty {
                let words = Set(norm.split(separator: " ").map(String.init))
                let hits = words.intersection(queryTerms).count
                if hits > 0 { score += 5.0 * Double(hits) }
            }
            if let cursor {
                let d = hypot(token.rect.center.x - cursor.x, token.rect.center.y - cursor.y)
                score += max(0.0, 2.0 - d * 3.0)
            }
            return (token, score)
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }

    private static func performOCR(
        on image: CGImage,
        isROICrop: Bool,
        languages: [String],
        accurate: Bool,
        box: ActiveOCRRequestBox
    ) throws -> [OCRToken] {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = !isROICrop
        if !languages.isEmpty {
            request.recognitionLanguages = languages
            request.automaticallyDetectsLanguage = true
        }
        box.install(request)

        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            if Task.isCancelled {
                throw AppError(code: .cancelled, userMessage: "OCR cancelled.")
            }
            throw AppError(
                code: .groundingFailed,
                userMessage: "Screen text recognition failed.",
                technicalDetail: error.localizedDescription,
                retryable: true
            )
        }

        let observations = request.results ?? []
        var tokens: [OCRToken] = []
        tokens.reserveCapacity(min(observations.count, 1000))
        for obs in observations.prefix(1000) {
            guard let candidate = obs.topCandidates(1).first else { continue }
            let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.unicodeScalars.count <= 180 else { continue }
            // Adaptive confidence: allow shorter UI glyphs/board coords (a1, d8, +, ×, OK) at >= 0.45.
            // The fast reader only reports 0.3, 0.5 or 1.
            let threshold: Float = trimmed.count <= 3 ? 0.45 : (accurate ? 0.70 : 0.45)
            guard candidate.confidence >= threshold else { continue }
            guard let rect = CoordinateMapper.visionRectToNormalized(obs.boundingBox) else { continue }
            tokens.append(OCRToken(text: trimmed, rect: rect, confidence: candidate.confidence))
        }
        return tokens
    }

    private static func makeWarmupImage() -> CGImage? {
        let width = 240
        let height = 60
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica" as CFString, 28, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: "Ready",
            attributes: [.font: font, .foregroundColor: CGColor(red: 0, green: 0, blue: 0, alpha: 1)]
        ))
        ctx.textPosition = CGPoint(x: 20, y: 18)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }
}
