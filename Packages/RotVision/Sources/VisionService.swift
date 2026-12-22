import AppKit
import CoreGraphics
import Foundation
import RotCore

/// Reasons that automatically trigger a full-Retina Pass-2 ROI zoom verification.
public enum ZoomTriggerReason: String, Sendable, Equatable {
    case lowConfidence
    case tinyArea
    case clusteredCandidates
    case denseGridKeyword
    case axDisagreement
    case modelRequested
}

public enum FusionResult: Sendable, Equatable {
    case grounded(GroundCandidate)
    case abstain(reason: String)
}

/// Prepared multi-tier context bundle handed to `RotBrain` for Tier 2 VLM pointing.
public struct GroundingBundle: Sendable {
    public let envelope: CaptureEnvelope
    public let providerImageData: Data
    public let providerImageSize: PixelSize
    public let preset: CaptureProviderPreset
    public let candidates: [GroundCandidate]
    public let somLookup: [Int: GroundCandidate]
    public let somImageData: Data?
    public let fastPathMatch: GroundCandidate?
    public let compactPromptIndex: String
    public let occludedByUI: Bool

    public init(
        envelope: CaptureEnvelope,
        providerImageData: Data,
        providerImageSize: PixelSize,
        preset: CaptureProviderPreset,
        candidates: [GroundCandidate],
        somLookup: [Int: GroundCandidate],
        somImageData: Data?,
        fastPathMatch: GroundCandidate?,
        compactPromptIndex: String,
        occludedByUI: Bool
    ) {
        self.envelope = envelope
        self.providerImageData = providerImageData
        self.providerImageSize = providerImageSize
        self.preset = preset
        self.candidates = candidates
        self.somLookup = somLookup
        self.somImageData = somImageData
        self.fastPathMatch = fastPathMatch
        self.compactPromptIndex = compactPromptIndex
        self.occludedByUI = occludedByUI
    }
}

/// Prepared Pass-2 ROI zoom payload (full Retina crop + outer ruler ticks + inverse descriptor).
public struct Pass2ROIPayload: Sendable {
    public let crop: ROICropDescriptor
    public let imageData: Data
    public let imageMimeType: String
    public let pixelSize: PixelSize
    public let reasons: [ZoomTriggerReason]
}

/// Pure cross-tier fusion, zoom gating, and abstention policy engine (Section 4.3 & 4.4).
public enum FusionEngine {
    private static let denseGridKeywords: [String] = [
        "chess", "board", "square", "queen", "king", "rook", "bishop", "knight", "pawn",
        "spreadsheet", "sheet", "excel", "cell", "column", "formula", "chart", "plot",
        "scatter", "timeline", "circuit", "pin", "diff", "gutter"
    ]

    /// Evaluates whether a Tier 2 Pass-1 prediction requires an automatic full-Retina zoom Pass 2.
    public static func shouldTriggerZoom(
        targetRect: NormalizedRect?,
        targetPoint: NormalizedPoint,
        confidence: Double,
        modelNeedsZoom: Bool,
        query: String,
        named: [GroundCandidate],
        allCandidates: [GroundCandidate]
    ) -> [ZoomTriggerReason] {
        var reasons: [ZoomTriggerReason] = []
        if modelNeedsZoom { reasons.append(.modelRequested) }
        if confidence < 0.78 { reasons.append(.lowConfidence) }
        if let rect = targetRect, rect.width * rect.height < 0.0015 {
            reasons.append(.tinyArea)
        }
        let lowered = query.lowercased()
        if denseGridKeywords.contains(where: { lowered.contains($0) }) {
            reasons.append(.denseGridKeyword)
        }
        if let rect = targetRect {
            let radius = max(0.015, 3.0 * max(rect.width, rect.height))
            let nearby = allCandidates.filter {
                hypot($0.point.x - targetPoint.x, $0.point.y - targetPoint.y) <= radius
            }
            if nearby.count >= 3 { reasons.append(.clusteredCandidates) }
        }
        // Check if a control with that name strongly disagrees with the VLM point.
        if let topLiteral = named.first(where: {
            $0.confidence >= 0.92 && ($0.source == "accessibility" || $0.source == "ax+vision")
        }), let litRect = topLiteral.rect {
            let diag = max(0.02, hypot(litRect.width, litRect.height))
            let dist = hypot(topLiteral.point.x - targetPoint.x, topLiteral.point.y - targetPoint.y)
            if dist > 1.5 * diag {
                reasons.append(.axDisagreement)
            }
        }
        return reasons
    }

    /// Detects whether any Rot UI panel rect covers the target point (+ padding halo).
    public static func isOccluded(
        point: NormalizedPoint,
        exclusionRects: [NormalizedRect],
        halo: Double = 0.015
    ) -> Bool {
        for rect in exclusionRects {
            if point.x >= rect.x - halo && point.x <= rect.maxX + halo &&
               point.y >= rect.y - halo && point.y <= rect.maxY + halo {
                return true
            }
        }
        return false
    }

    /// Fuses Tier 0/1 candidates with optional Tier 2 Pass 1 and Pass 2 ROI-verified predictions.
    public static func fuse(
        tier01Candidates: [GroundCandidate],
        somLookup: [Int: GroundCandidate] = [:],
        pass1Label: String? = nil,
        pass1Point: NormalizedPoint? = nil,
        pass1Box: NormalizedRect? = nil,
        pass1RefId: Int? = nil,
        pass1Confidence: Double = 0.0,
        pass2Label: String? = nil,
        pass2Point: NormalizedPoint? = nil,
        pass2Box: NormalizedRect? = nil,
        pass2Confidence: Double? = nil,
        abstentionThreshold: Double = 0.60
    ) -> FusionResult {
        // 1. If the model selected a Set-of-Mark ID directly, snap cleanly to that exact AX/OCR box.
        if let refId = pass1RefId, let ref = somLookup[refId] {
            return .grounded(GroundCandidate(
                id: ref.id,
                label: pass2Label ?? pass1Label ?? ref.label,
                point: ref.rect?.center ?? ref.point,
                rect: ref.rect,
                confidence: max(0.95, ref.confidence),
                source: "som+" + ref.source
            ))
        }

        // 2. If Pass 2 ran, compare Pass 1 and Pass 2 agreement cleanly.
        if let p2 = pass2Point {
            let p2Conf = pass2Confidence ?? 0.0
            if p2Conf < 0.65 {
                return .abstain(reason: "Verification zoom was not confident enough to place a reliable pointer.")
            }
            if let p1 = pass1Point {
                let width = max(0.02, pass2Box?.width ?? pass1Box?.width ?? 0.04)
                let dist = hypot(p2.x - p1.x, p2.y - p1.y)
                if dist > width && p2Conf < 0.80 {
                    return .abstain(reason: "Initial and zoomed passes disagreed on the exact location.")
                }
            }
            // Snap to matching AX/OCR box center when Pass 2 lands neatly inside it (eliminates 5–15 px jitter).
            if let snapped = nearestContainingCandidate(point: p2, in: tier01Candidates) {
                return .grounded(GroundCandidate(
                    id: snapped.id,
                    label: pass2Label ?? pass1Label ?? snapped.label,
                    point: snapped.rect?.center ?? snapped.point,
                    rect: snapped.rect,
                    confidence: max(p2Conf, 0.92),
                    source: "zoom+" + snapped.source
                ))
            }
            return .grounded(GroundCandidate(
                label: pass2Label ?? pass1Label ?? "Target",
                point: p2,
                rect: pass2Box,
                confidence: p2Conf,
                source: "vlm_zoom"
            ))
        }

        // 3. Single-pass Tier 2 result fused with Tier 0/1 boxes.
        if let p1 = pass1Point {
            guard pass1Confidence >= abstentionThreshold else {
                return .abstain(reason: "Confidence (\(Int((pass1Confidence * 100).rounded()))%) is below threshold.")
            }
            if let snapped = nearestContainingCandidate(point: p1, in: tier01Candidates) {
                return .grounded(GroundCandidate(
                    id: snapped.id,
                    label: pass1Label ?? snapped.label,
                    point: snapped.rect?.center ?? snapped.point,
                    rect: snapped.rect,
                    confidence: max(pass1Confidence, 0.90),
                    source: "vlm+" + snapped.source
                ))
            }
            return .grounded(GroundCandidate(
                label: pass1Label ?? "Target",
                point: p1,
                rect: pass1Box,
                confidence: pass1Confidence,
                source: "vlm"
            ))
        }

        // 4. Deterministic Tier 0/1 fallback when unambiguous.
        if let best = tier01Candidates.first, best.confidence >= 0.90 {
            if tier01Candidates.count >= 2 && abs(best.confidence - tier01Candidates[1].confidence) < 0.04 {
                return .abstain(reason: "Multiple matching elements found; please clarify which one you mean.")
            }
            return .grounded(best)
        }
        return .abstain(reason: "No reliable target found on the current screen.")
    }

    private static func nearestContainingCandidate(
        point: NormalizedPoint,
        in candidates: [GroundCandidate]
    ) -> GroundCandidate? {
        candidates
            .filter { cand in
                guard let rect = cand.rect else { return false }
                let diag = hypot(rect.width, rect.height)
                guard diag <= 0.35 else { return false }
                return point.x >= rect.x && point.x <= rect.maxX && point.y >= rect.y && point.y <= rect.maxY
            }
            .min { a, b in
                let areaA = (a.rect?.width ?? 1) * (a.rect?.height ?? 1)
                let areaB = (b.rect?.width ?? 1) * (b.rect?.height ?? 1)
                return areaA < areaB
            }
    }
}

/// Unified multi-tier Vision service implementing `RotCore.VisionServicing`.
public actor VisionService: VisionServicing {
    public let captureEngine: ScreenCaptureEngine
    public let axProvider: AXGroundingProvider
    public let ocrEngine: VisionOCREngine
    private let backgroundProvider = AXGroundingProvider(wallClockBudgetSeconds: 0.8, ipcTimeoutSeconds: 0.15)
    /// Whether the user keeps Rot away from a web address.
    private let siteCheck: @Sendable (String) async -> Bool

    /// Pixels, AX and OCR are published in one operation. A failed OCR attempt
    /// produces an empty list and cannot inherit the previous question's tokens.
    private struct Evidence {
        let master: MasterCaptureRecord
        let frame: CapturedFrame
        let origin: AmbientOrigin?
        let ax: AXTreeSnapshot
        let tokens: [OCRToken]
        let view: ScreenView?
        let expires: ContinuousClock.Instant
    }
    private var evidence: Evidence?
    private var generation = UUID()
    private var defaultPreset: CaptureProviderPreset

    public init(
        captureEngine: ScreenCaptureEngine = ScreenCaptureEngine(),
        axProvider: AXGroundingProvider = AXGroundingProvider(),
        ocrEngine: VisionOCREngine = VisionOCREngine(),
        defaultPreset: CaptureProviderPreset = .gemini,
        siteCheck: @escaping @Sendable (String) async -> Bool = { _ in false }
    ) {
        self.siteCheck = siteCheck
        self.captureEngine = captureEngine
        self.axProvider = axProvider
        self.ocrEngine = ocrEngine
        self.defaultPreset = defaultPreset
    }

    /// Starts non-blocking Vision OCR warmup at app launch without stalling user turns.
    public func prewarm() async {
        await ocrEngine.prewarm()
    }

    public func invalidateCaches() async {
        generation = UUID()
        evidence = nil
        await captureEngine.clearMasters()
        await ocrEngine.cancelAll()
    }

    /// Decides what one look may show. Each window is checked by itself, and one that fails is covered.
    /// Only a problem with the window the question is about stops the look, because that would make the answer useless.
    private func plan(display: CGDirectDisplayID, origin: AmbientOrigin?) async throws -> (ScreenView, AXTreeSnapshot) {
        let area = CGDisplayBounds(display), windows = ScreenCaptureEngine.windows(on: display)
        let blocked = await captureEngine.blockedBundles(in: windows)
        var plan = ScreenPlan(windows: windows, display: area, own: captureEngine.ownBundleIds, blockedBundles: blocked)
        let frontPid = origin?.processID ?? plan.toCheck.first?.ownerPid
        if let bundle = origin?.bundleId.lowercased(), blocked.contains(bundle) {
            throw ScreenCaptureEngine.paused("The app in front is on the Sensitive App Blocklist.")
        }
        async let system = Task.detached { AXGroundingProvider.systemItems(frontPid: frontPid, displayFrameCG: area) }.value
        let apps = Dictionary(grouping: plan.toCheck, by: \.ownerPid)
        let reads = await withTaskGroup(of: [AXGroundingProvider.WindowRead].self) { [axProvider, backgroundProvider] group in
            for (pid, own) in apps {
                // Windows behind get less time. One that is too slow to check is covered instead of waited for.
                let reader = pid == frontPid ? axProvider : backgroundProvider
                group.addTask { reader.read(own, displayFrameCG: area) }
            }
            var all: [AXGroundingProvider.WindowRead] = []
            for await read in group { all += read }
            return all
        }
        try Task.checkCancellation()

        let focused = reads.first { $0.window.ownerPid == frontPid && $0.isFocused } ?? reads.first { $0.window.ownerPid == frontPid }
        let front = focused?.host(in: reads) ?? focused
        var hidden = plan.blocked + plan.attachPieces(listed: reads.map(\.window))
        for read in reads {
            let bundle = read.window.bundleId ?? "", isFront = read.window.windowId == front?.window.windowId
            var problem: String?
            if read.tree.truncated { problem = "The window in front could not be fully checked for password fields." }
            if ScreenSource.isBrowser(bundle) {
                // Address suggestions and other bubbles have no page of their own. They belong to the page they opened over.
                if let address = read.address ?? read.host(in: reads)?.address {
                    if await siteCheck(address) { problem = "The site in front is on the blocked list." }
                } else { problem = "The address of the page in front could not be read." }
            }
            guard let problem else { continue }
            if isFront, origin != nil { throw ScreenCaptureEngine.paused(problem) }
            hidden.append(read.window)
        }
        let hiddenIDs = Set(hidden.map(\.windowId))
        hidden += plan.all.filter { window in plan.pieces[window.windowId].map(hiddenIDs.contains) ?? false && !hiddenIDs.contains(window.windowId) }
        if let frontPid, front == nil, plan.toCheck.contains(where: { $0.ownerPid == frontPid }) {
            throw ScreenCaptureEngine.paused("The window in front could not be read yet.")
        }

        let shown = reads.filter { read in !hidden.contains { $0.windowId == read.window.windowId } }
        // The window in front first, then the Dock and menu bar, then whatever shows behind.
        let ordered = shown.filter { $0.window.windowId == front?.window.windowId } + shown.filter { $0.window.windowId != front?.window.windowId }
        func visible(_ read: AXGroundingProvider.WindowRead) -> [AXElementSnapshot] {
            read.tree.elements.filter { plan.isShowing(CGPoint(x: $0.frameCG.midX, y: $0.frameCG.midY), of: read.window) }
        }
        // macOS still lists the menu bar while a full-screen app hides it.
        let isFullScreen = front?.isFullScreen ?? false
        let outside = await system.filter { !isFullScreen || !$0.label.hasSuffix("(menu bar)") }
        let elements = (ordered.first.map(visible) ?? []) + outside + ordered.dropFirst().flatMap(visible)
        let secure = shown.flatMap { read in
            read.tree.secureFieldRectsCG.map { CGPath(rect: $0, transform: nil).intersection(plan.showing(read.window)) }
        }
        let view = ScreenView(plan: plan, front: front?.window, bundleId: origin?.bundleId ?? front?.window.bundleId, hidden: hidden, secure: secure)
        return (view, AXTreeSnapshot(
            windowId: front?.window.windowId, ownerPid: front?.window.ownerPid ?? 0, windowTitleHash: front?.window.titleHash,
            elements: elements, secureFieldRectsCG: shown.flatMap(\.tree.secureFieldRectsCG)
        ))
    }

    /// A fresh picture for keeping marks attached. It is only compared on this Mac and never sent, so nothing is read again.
    public func trackingFrame(for frame: CaptureEnvelope) async throws -> MasterCaptureRecord {
        guard let evidence, evidence.frame.envelope == frame, await captureEngine.stillCurrent(frame) else { throw ScreenCaptureEngine.paused }
        let windows = ScreenCaptureEngine.windows(on: frame.displayId)
        let blocked = await captureEngine.blockedBundles(in: windows)
        let plan = ScreenPlan(windows: windows, display: frame.logicalFrameCG, own: captureEngine.ownBundleIds, blockedBundles: blocked)
        let view = ScreenView(plan: plan, front: nil, bundleId: frame.bundleId, hidden: plan.blocked, secure: evidence.view?.secure ?? [])
        return try await captureEngine.captureMaster(displayId: frame.displayId, view: view, keep: false)
    }

    public func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode) async throws -> CapturedFrame {
        try await capture(displayId: displayId, mode: mode, origin: nil)
    }

    public func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode, origin: AmbientOrigin?) async throws -> CapturedFrame {
        guard mode != .off, !Task.isCancelled else { throw ScreenCaptureEngine.paused }
        let display = try await resolveDisplayId(preferred: displayId)
        try Task.checkCancellation()
        if mode == .cached {
            guard let evidence, evidence.origin?.isSamePlace(as: origin) ?? (origin == nil), evidence.frame.envelope.displayId == display,
                  evidence.expires > .now else {
                throw AppError(code: .captureFailed, userMessage: "No matching cached screen. Choose Current to capture again.")
            }
            return evidence.frame
        }
        let epoch = UUID()
        generation = epoch
        evidence = nil
        let (view, ax) = try await plan(display: display, origin: origin)
        guard generation == epoch, !Task.isCancelled else { throw CancellationError() }
        let master = try await captureEngine.captureMaster(displayId: display, view: view)
        let tokens = try? await ocrEngine.recognize(in: master.image)
        guard generation == epoch, !Task.isCancelled else { throw CancellationError() }
        return try prepareFrame(master: master, ax: ax, tokens: tokens, origin: origin, view: view)
    }

    func prepareFrame(master: MasterCaptureRecord, ax: AXTreeSnapshot, tokens: [OCRToken]?,
                      origin: AmbientOrigin?, view: ScreenView? = nil, now: ContinuousClock.Instant = .now) throws -> CapturedFrame {
        evidence = nil
        guard !ax.truncated, master.envelope.windowId == ax.windowId,
              (master.windowMetadata?.ownerPid ?? 0) == ax.ownerPid, master.envelope.windowTitleHash == ax.windowTitleHash,
              ax.secureFieldRectsCG.isEmpty || master.redacted else { throw ScreenCaptureEngine.paused }
        guard let (jpegData, _) = ScreenCaptureEngine.encodeForProvider(master.image, preset: defaultPreset) else {
            throw AppError(code: .captureFailed, userMessage: "Failed to encode screen capture.")
        }
        let summary = VisionOCREngine.selectTopTokens(tokens ?? [], limit: 80).map(\.text).joined(separator: " | ")
        let frame = CapturedFrame(envelope: master.envelope, jpegData: jpegData, redacted: master.redacted,
                                  ocrSummary: summary.isEmpty ? nil : summary)
        evidence = Evidence(master: master, frame: frame, origin: origin, ax: ax, tokens: tokens ?? [], view: view,
                            expires: now.advanced(by: .seconds(30)))
        return frame
    }

    public func ground(target: String, in frame: CapturedFrame) async throws -> [GroundCandidate] {
        guard let evidence, evidence.frame == frame else { return [] }
        let ocrTokens = evidence.tokens
        let axElements = evidence.ax.elements
        let axMatches = AXLabelMatcher.match(
            query: target,
            elements: axElements,
            displayPixels: frame.envelope.capturePixels
        )
        let merged = SpatialDeduplicator.merge(axItems: axElements, ocrItems: ocrTokens)
        let parsed = AXLabelMatcher.parseTargetQuery(target)
        let normTarget = parsed.phrase
        let targetWords = Set(normTarget.split(separator: " ").map(String.init))

        let ocrMatches = merged.filter { cand in
            cand.source == "vision" && !normTarget.isEmpty && {
                let normLabel = AXLabelMatcher.normalize(cand.label)
                if normLabel == normTarget || normLabel.contains(normTarget) { return true }
                let words = Set(normLabel.split(separator: " ").map(String.init))
                let hits = words.intersection(targetWords).count
                return !targetWords.isEmpty && Double(hits) / Double(targetWords.count) >= 0.75
            }()
        }

        let combined = (axMatches + ocrMatches)
            .sorted { $0.confidence > $1.confidence }
        // Deduplicate identical rects keeping highest confidence.
        var unique: [GroundCandidate] = []
        for item in combined {
            if !unique.contains(where: { existing in
                guard let r1 = existing.rect, let r2 = item.rect else { return false }
                return SpatialDeduplicator.iou(r1, r2) > 0.65
            }) {
                unique.append(item)
            }
        }
        return unique
    }

    // MARK: - Tier 2 Helpers (SoM Bundle & Full-Retina Pass 2 ROI Crop)

    /// Prepares a compact Tier 0+1 candidate bundle (plus optional Set-of-Mark image) for `RotBrain`.
    public func prepareGroundingBundle(
        query: String,
        for frame: CapturedFrame,
        preset: CaptureProviderPreset? = nil,
        cursor: NormalizedPoint? = nil,
        exclusionRects: [NormalizedRect] = [],
        enableSoM: Bool = true
    ) async -> GroundingBundle {
        let activePreset = preset ?? defaultPreset
        let source = evidence?.frame == frame ? evidence : nil
        let axElements = source?.ax.elements ?? []
        let ocrTokens = source?.tokens ?? []
        let topTokens = VisionOCREngine.selectTopTokens(ocrTokens, cursor: cursor, query: query, limit: 250)
        let merged = SpatialDeduplicator.merge(axItems: axElements, ocrItems: topTokens)

        let localCandidates = (try? await ground(target: query, in: frame)) ?? []
        let fastPath: GroundCandidate? = {
            guard let top = localCandidates.first, top.confidence >= 0.96, top.source.contains("ax") || top.source == "accessibility" else {
                return nil
            }
            if localCandidates.count >= 2 && abs(top.confidence - localCandidates[1].confidence) < 0.04 {
                return nil
            }
            return top
        }()
        let occluded = fastPath.map { FusionEngine.isOccluded(point: $0.point, exclusionRects: exclusionRects) } ?? false

        // Whatever matches the question goes first. The rest follows in screen order.
        let wanted = localCandidates.compactMap(\.rect), asked = Set(AXLabelMatcher.normalize(query).split(separator: " ").map(String.init))
        func matches(_ item: GroundCandidate) -> Bool {
            item.rect.map(wanted.contains) ?? false || AXLabelMatcher.nameWords(item.label).isSubset(of: asked)
        }
        let ranked = merged.filter(matches) + merged.filter { !matches($0) }
        let promptIndex = ranked.prefix(40).enumerated().map { idx, cand in
            let r = cand.rect
            let boxStr = r.map {
                String(format: "[%.0f,%.0f,%.0f,%.0f]", $0.x * 1000, $0.y * 1000, $0.maxX * 1000, $0.maxY * 1000)
            } ?? String(format: "(%.0f,%.0f)", cand.point.x * 1000, cand.point.y * 1000)
            return "#\(idx + 1) [\(cand.source)] \(cand.label) @ \(boxStr)"
        }.joined(separator: "\n")

        var providerData = frame.jpegData
        var providerSize = activePreset.targetSize(for: frame.envelope.capturePixels)
        var somLookup: [Int: GroundCandidate] = [:]
        var somData: Data? = nil

        if let master = source?.master {
            if let encoded = ScreenCaptureEngine.encodeForProvider(master.image, preset: activePreset) {
                providerData = encoded.0
                providerSize = encoded.1
            }
            if enableSoM, !merged.isEmpty,
               let scaled = ImageEncoding.resize(master.image, to: providerSize),
               let annotated = OverlayAnnotator.renderSetOfMark(image: scaled, candidates: merged, maxMarks: 40) {
                somLookup = annotated.lookup
                somData = ImageEncoding.encodeJPEG(annotated.image, quality: activePreset.jpegQuality)
            }
        }

        return GroundingBundle(
            envelope: frame.envelope,
            providerImageData: providerData,
            providerImageSize: providerSize,
            preset: activePreset,
            candidates: ranked,
            somLookup: somLookup,
            somImageData: somData,
            fastPathMatch: fastPath,
            compactPromptIndex: promptIndex,
            occludedByUI: occluded
        )
    }

    /// Crops directly from the full-resolution Retina master CGImage and adds outer coordinate ruler ticks.
    public func buildPass2ROICrop(
        for frame: CapturedFrame,
        around targetRect: NormalizedRect,
        reasons: [ZoomTriggerReason],
        paddingFactor: Double = 3.0,
        addCoordinateRuler: Bool = true
    ) async -> Pass2ROIPayload? {
        guard let evidence, evidence.frame == frame else { return nil }
        let master = evidence.master
        guard !Task.isCancelled else {
            return nil
        }
        let baseCrop = CoordinateMapper.makeROICrop(
            around: targetRect,
            paddingFactor: paddingFactor,
            envelope: frame.envelope
        )
        guard let cropped = OverlayAnnotator.cropROI(from: master.image, rect: baseCrop.sourceRect, maxLongEdge: 1568) else {
            return nil
        }
        let finalImage: CGImage
        let finalDesc: ROICropDescriptor
        if addCoordinateRuler,
           let ruled = OverlayAnnotator.renderRulerBorder(image: cropped, sourceRect: baseCrop.sourceRect) {
            finalImage = ruled.image
            finalDesc = ruled.descriptor
        } else {
            finalImage = cropped
            finalDesc = ROICropDescriptor(
                sourceRect: baseCrop.sourceRect,
                marginX: 0,
                marginY: 0,
                cropPixels: PixelSize(width: cropped.width, height: cropped.height)!
            )
        }
        guard let png = ImageEncoding.encodePNG(finalImage) else { return nil }
        return Pass2ROIPayload(
            crop: finalDesc,
            imageData: png,
            imageMimeType: "image/png",
            pixelSize: PixelSize(width: finalImage.width, height: finalImage.height)!,
            reasons: reasons
        )
    }

    /// Converts a Pass-2 model prediction back into full-display coordinates using the deterministic inverse transform.
    public func invertPass2Prediction(
        first: Double,
        second: Double,
        box: (Double, Double, Double, Double)? = nil,
        space: ModelCoordinateSpace,
        crop: ROICropDescriptor
    ) -> (point: NormalizedPoint, rect: NormalizedRect?) {
        let point = CoordinateMapper.roiModelPointToDisplay(first: first, second: second, space: space, crop: crop)
        let rect = box.map { CoordinateMapper.roiModelBoxToDisplay($0, space: space, crop: crop) }
        return (point, rect)
    }

    private func resolveDisplayId(preferred: CGDirectDisplayID?) async throws -> CGDirectDisplayID {
        if let preferred { return preferred }
        let displays = await MainActor.run { CoordinateMapper.liveDisplays() }
        let mouseCG = await MainActor.run {
            let mainH = CGDisplayBounds(CGMainDisplayID()).height
            return CoordinateMapper.appKitPointToCG(NSEvent.mouseLocation, primaryHeight: mainH)
        }
        let frontWindowFrame: CGRect? = {
            let ownPid = ProcessInfo.processInfo.processIdentifier
            guard let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  frontPid != ownPid,
                  let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]] else { return nil }
            for item in list {
                guard item[kCGWindowOwnerPID as String] as? pid_t == frontPid,
                      item[kCGWindowLayer as String] as? Int == 0,
                      let raw = item[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: raw),
                      rect.width >= 80, rect.height >= 50 else { continue }
                return rect
            }
            return nil
        }()
        guard let selected = CoordinateMapper.selectDisplayId(
            displays: displays,
            focusedWindowFrameCG: frontWindowFrame,
            mouseLocationCG: mouseCG
        ) else {
            throw AppError(
                code: .captureFailed,
                userMessage: "No active display is available to capture.",
                technicalDetail: "CoordinateMapper.liveDisplays() returned empty"
            )
        }
        return selected
    }
}
