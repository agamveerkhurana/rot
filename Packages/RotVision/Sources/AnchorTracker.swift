import CoreGraphics
import CoreVideo
import Foundation
import Vision
import RotCore

public enum OffscreenEdge: String, Sendable, Equatable, Codable {
    case top
    case bottom
    case left
    case right
}

public enum AnchorState: String, Sendable, Equatable, Codable {
    case active
    case offscreen
    case pausedWindowHidden
    case stale
    case invalidated
}

public enum TrackingStrategy: String, Sendable, Equatable, Codable {
    case axBounds
    case windowDelta
    case visionRegistration
    case visionObject
    case none
}

public enum AnchorInvalidationEvent: Sendable, Equatable {
    case modifierKey
    case textTyping
    case neutralClick
    case scrollWheel
    case windowMoved(CGWindowID, CGRect)
    case windowTitleChanged(CGWindowID, Int?)
    case windowHidden(CGWindowID)
    case windowRestored(CGWindowID, Int?, Date)
    case spaceChanged
    case appSwitched(pid_t)
    case userEscape
}

/// Anchored mark tracked across scroll, window drag, resize, Space switch, and video changes.
public struct TrackedAnchor: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var mark: DrawMark
    public let displayId: CGDirectDisplayID
    public let windowId: CGWindowID?
    public let ownerPid: pid_t?
    public let windowTitleHash: Int?
    public var windowFrameCG: CGRect?
    public var lastRect: RotCore.NormalizedRect
    public var keyframeRect: RotCore.NormalizedRect
    public var state: AnchorState
    public var offscreenEdge: OffscreenEdge?
    public var hiddenAt: Date?

    public init(
        id: UUID = UUID(),
        mark: DrawMark,
        displayId: CGDirectDisplayID,
        windowId: CGWindowID? = nil,
        ownerPid: pid_t? = nil,
        windowTitleHash: Int? = nil,
        windowFrameCG: CGRect? = nil,
        initialRect: RotCore.NormalizedRect
    ) {
        self.id = id
        self.mark = mark
        self.displayId = displayId
        self.windowId = windowId
        self.ownerPid = ownerPid
        self.windowTitleHash = windowTitleHash
        self.windowFrameCG = windowFrameCG
        self.lastRect = initialRect
        self.keyframeRect = initialRect
        self.state = .active
        self.offscreenEdge = nil
        self.hiddenAt = nil
    }
}

public struct TrackingUpdate: Sendable, Equatable {
    public let anchor: TrackedAnchor
    public let deltaNormalized: CGVector
    public let strategy: TrackingStrategy
}

/// Pure floating-point shift, offscreen-edge detection, and smart invalidation helpers.
public enum TrackingGeometry {
    /// Shifts `rect` by normalized `(dx, dy)` using floating-point precision (zero `Int` truncation drift!).
    /// Returns `(shiftedRect, offscreenEdge)` — preserving edge chevrons instead of silently dropping marks.
    public static func shift(
        _ rect: RotCore.NormalizedRect,
        dx: Double,
        dy: Double
    ) -> (rect: RotCore.NormalizedRect, offscreenEdge: OffscreenEdge?) {
        let newX = rect.x + dx
        let newY = rect.y + dy
        let newMaxX = newX + rect.width
        let newMaxY = newY + rect.height
        let edge: OffscreenEdge?
        if newMaxY <= 0.005 { edge = .top }
        else if newY >= 0.995 { edge = .bottom }
        else if newMaxX <= 0.005 { edge = .left }
        else if newX >= 0.995 { edge = .right }
        else { edge = nil }

        let clamped = RotCore.NormalizedRect.clamped(x: newX, y: newY, width: rect.width, height: rect.height)
        return (clamped, edge)
    }

    /// Shifts a `DrawMark` in floating point using `(dx, dy)`.
    public static func shiftMark(_ mark: DrawMark, dx: Double, dy: Double) -> DrawMark {
        let newAnchor = RotCore.NormalizedPoint.clamped(x: mark.anchor.x + dx, y: mark.anchor.y + dy)
        let newEnd = mark.end.map { RotCore.NormalizedPoint.clamped(x: $0.x + dx, y: $0.y + dy) }
        let newRect = mark.rect.map { shift($0, dx: dx, dy: dy).rect }
        let newPoints = mark.points?.map { RotCore.NormalizedPoint.clamped(x: $0.x + dx, y: $0.y + dy) }
        return DrawMark(
            id: mark.id,
            turnId: mark.turnId,
            displayId: mark.displayId,
            kind: mark.kind,
            anchor: newAnchor,
            end: newEnd,
            rect: newRect,
            points: newPoints,
            label: mark.label,
            colorToken: mark.colorToken,
            ttlSeconds: mark.ttlSeconds,
            confidence: mark.confidence
        )
    }

    /// Computes remaining viewport overlap ratio [0, 1] to decide when to re-keyframe registration.
    public static func viewportShiftOverlap(dx: Double, dy: Double) -> Double {
        let ox = max(0.0, 1.0 - abs(dx))
        let oy = max(0.0, 1.0 - abs(dy))
        return ox * oy
    }

    /// Distinguishes harmless modifier/typing/click events from real invalidation events.
    public static func reaction(
        for event: AnchorInvalidationEvent,
        anchor: TrackedAnchor,
        restoreGraceSeconds: TimeInterval = 30.0
    ) -> AnchorState {
        switch event {
        case .modifierKey, .textTyping, .neutralClick, .scrollWheel:
            return anchor.state
        case .userEscape:
            return .invalidated
        case .windowTitleChanged(let wid, let newTitle):
            if anchor.windowId == wid && anchor.windowTitleHash != newTitle {
                return .invalidated
            }
            return anchor.state
        case .windowHidden(let wid):
            if anchor.windowId == wid { return .pausedWindowHidden }
            return anchor.state
        case .windowRestored(let wid, let titleHash, let now):
            guard anchor.windowId == wid, anchor.state == .pausedWindowHidden else { return anchor.state }
            guard anchor.windowTitleHash == titleHash else { return .invalidated }
            if let hiddenAt = anchor.hiddenAt, now.timeIntervalSince(hiddenAt) <= restoreGraceSeconds {
                return .active
            }
            return .invalidated
        case .spaceChanged:
            return .pausedWindowHidden
        case .appSwitched(let pid):
            if let owner = anchor.ownerPid, owner != pid {
                return .pausedWindowHidden
            }
            return anchor.state == .pausedWindowHidden ? .active : anchor.state
        case .windowMoved(let wid, let newFrame):
            guard anchor.windowId == wid, let old = anchor.windowFrameCG else { return anchor.state }
            let resized = abs(old.width - newFrame.width) > 2.0 || abs(old.height - newFrame.height) > 2.0
            return resized ? .stale : .active
        }
    }
}

/// 4-tier default-ON visual tracker:
///   Tier 1: AX element bounds re-query (<2 ms, 0.0 px drift)
///   Tier 2: Window geometry delta (<1 ms, zero screenshot)
///   Tier 3: `VNTranslationalImageRegistrationRequest` anchored-keyframe viewport registration (diagonal + unfocused scroll!)
///   Tier 4: `VNTrackObjectRequest` fallback for independently moving panes/video objects
public actor AnchorTracker {
    public typealias AXBoundsQuery = @Sendable (UUID) async -> CGRect?
    public typealias WindowFrameQuery = @Sendable (CGWindowID) -> WindowMetadata?

    private var anchors: [UUID: TrackedAnchor] = [:]
    private var keyframeBuffers: [CGDirectDisplayID: CVPixelBuffer] = [:]
    private var objectRequests: [UUID: VNTrackObjectRequest] = [:]
    private var sequenceHandlers: [UUID: VNSequenceRequestHandler] = [:]

    private let axBoundsQuery: AXBoundsQuery?
    private let windowFrameQuery: WindowFrameQuery
    private let restoreGraceSeconds: TimeInterval

    public init(
        restoreGraceSeconds: TimeInterval = 30.0,
        axBoundsQuery: AXBoundsQuery? = nil,
        windowFrameQuery: @escaping WindowFrameQuery = { ScreenCaptureEngine.windowMetadata(for: $0) }
    ) {
        self.restoreGraceSeconds = restoreGraceSeconds
        self.axBoundsQuery = axBoundsQuery
        self.windowFrameQuery = windowFrameQuery
    }

    public func track(anchor: TrackedAnchor, keyframeGrayBuffer: CVPixelBuffer? = nil) {
        anchors[anchor.id] = anchor
        if let keyframeGrayBuffer {
            keyframeBuffers[anchor.displayId] = keyframeGrayBuffer
        }
        objectRequests.removeValue(forKey: anchor.id)
        sequenceHandlers.removeValue(forKey: anchor.id)
    }

    public func replaceKeyframe(_ buffer: CVPixelBuffer, for displayId: CGDirectDisplayID) {
        keyframeBuffers[displayId] = buffer
        for (id, var anchor) in anchors where anchor.displayId == displayId {
            anchor.keyframeRect = anchor.lastRect
            anchors[id] = anchor
        }
    }

    public func clear() {
        anchors.removeAll()
        keyframeBuffers.removeAll()
        objectRequests.removeAll()
        sequenceHandlers.removeAll()
    }

    public func currentAnchors() -> [TrackedAnchor] {
        Array(anchors.values)
    }

    public func apply(event: AnchorInvalidationEvent, now: Date = Date()) -> [TrackedAnchor] {
        var updated: [TrackedAnchor] = []
        for (id, var anchor) in anchors {
            let nextState = TrackingGeometry.reaction(
                for: event,
                anchor: anchor,
                restoreGraceSeconds: restoreGraceSeconds
            )
            if nextState == .pausedWindowHidden && anchor.state != .pausedWindowHidden {
                anchor.hiddenAt = now
            } else if nextState == .active {
                anchor.hiddenAt = nil
            }
            anchor.state = nextState
            if nextState == .invalidated {
                anchors.removeValue(forKey: id)
                objectRequests.removeValue(forKey: id)
                sequenceHandlers.removeValue(forKey: id)
            } else {
                anchors[id] = anchor
                updated.append(anchor)
            }
        }
        return updated
    }

    /// Runs Tiers 1 -> 2 (zero screenshot!) across all tracked anchors on `displayFrameCG`.
    public func updateWithoutPixels(displayFrameCG: CGRect, now: Date = Date()) async -> [TrackingUpdate] {
        var updates: [TrackingUpdate] = []
        for (id, var anchor) in anchors where anchor.state == .active || anchor.state == .offscreen {
            // Tier 1: AX bounds re-query (<2 ms, exact 0.0 px drift).
            if let axBoundsQuery, let freshCG = await axBoundsQuery(id),
               let freshNorm = CoordinateMapper.cgRectToNormalizedClipped(freshCG, in: displayFrameCG) {
                let dx = freshNorm.center.x - anchor.lastRect.center.x
                let dy = freshNorm.center.y - anchor.lastRect.center.y
                anchor.mark = TrackingGeometry.shiftMark(anchor.mark, dx: dx, dy: dy)
                anchor.lastRect = freshNorm
                anchor.offscreenEdge = nil
                anchor.state = .active
                anchors[id] = anchor
                updates.append(TrackingUpdate(anchor: anchor, deltaNormalized: CGVector(dx: dx, dy: dy), strategy: .axBounds))
                continue
            }

            // Tier 2: Window geometry delta (<1 ms, handles drag/hide/Space switch).
            if let wid = anchor.windowId {
                guard let meta = windowFrameQuery(wid), meta.isOnScreen else {
                    anchor.state = .pausedWindowHidden
                    anchor.hiddenAt = anchor.hiddenAt ?? now
                    anchors[id] = anchor
                    updates.append(TrackingUpdate(anchor: anchor, deltaNormalized: .zero, strategy: .windowDelta))
                    continue
                }
                if let oldTitle = anchor.windowTitleHash, meta.titleHash != oldTitle {
                    anchors.removeValue(forKey: id)
                    continue
                }
                if let oldFrame = anchor.windowFrameCG, displayFrameCG.width > 0, displayFrameCG.height > 0 {
                    let resized = abs(oldFrame.width - meta.frameCG.width) > 2.0 || abs(oldFrame.height - meta.frameCG.height) > 2.0
                    let dx = Double((meta.frameCG.minX - oldFrame.minX) / displayFrameCG.width)
                    let dy = Double((meta.frameCG.minY - oldFrame.minY) / displayFrameCG.height)
                    if resized {
                        anchor.state = .stale
                        anchor.windowFrameCG = meta.frameCG
                        anchors[id] = anchor
                        updates.append(TrackingUpdate(anchor: anchor, deltaNormalized: .zero, strategy: .windowDelta))
                        continue
                    }
                    if abs(dx) > 1e-5 || abs(dy) > 1e-5 {
                        let shifted = TrackingGeometry.shift(anchor.lastRect, dx: dx, dy: dy)
                        anchor.mark = TrackingGeometry.shiftMark(anchor.mark, dx: dx, dy: dy)
                        anchor.lastRect = shifted.rect
                        anchor.keyframeRect = TrackingGeometry.shift(anchor.keyframeRect, dx: dx, dy: dy).rect
                        anchor.offscreenEdge = shifted.offscreenEdge
                        anchor.state = shifted.offscreenEdge == nil ? .active : .offscreen
                        anchor.windowFrameCG = meta.frameCG
                        anchors[id] = anchor
                        updates.append(TrackingUpdate(anchor: anchor, deltaNormalized: CGVector(dx: dx, dy: dy), strategy: .windowDelta))
                        continue
                    }
                }
            }
        }
        return updates
    }

    /// Runs Tier 3 (anchored-keyframe `VNTranslationalImageRegistrationRequest`) and Tier 4 (`VNTrackObjectRequest`)
    /// directly on a compact grayscale `CVPixelBuffer` (zero JPEG encode/decode!).
    public func updateWithPixelBuffer(
        _ currentBuffer: CVPixelBuffer,
        displayId: CGDirectDisplayID
    ) -> [TrackingUpdate] {
        guard let keyframe = keyframeBuffers[displayId] else { return [] }
        let width = Double(CVPixelBufferGetWidth(currentBuffer))
        let height = Double(CVPixelBufferGetHeight(currentBuffer))
        guard width > 0, height > 0 else { return [] }

        // Tier 3: Global 2D translational registration against the ANCHORED keyframe (zero cumulative drift!).
        var regShift: (dx: Double, dy: Double)?
        let request = VNTranslationalImageRegistrationRequest(targetedCVPixelBuffer: currentBuffer, options: [:])
        let handler = VNImageRequestHandler(cvPixelBuffer: keyframe, options: [:])
        if (try? handler.perform([request])) != nil,
           let observation = request.results?.first as? VNImageTranslationAlignmentObservation {
            // VNTranslationalImageRegistrationRequest returns the transform aligning
            // `current` onto `keyframe` in Vision Y-up pixel space.
            // Invert X and keep Y sign to get keyframe -> current in top-left Y-down coords.
            let tx = -Double(observation.alignmentTransform.tx) / width
            let ty = Double(observation.alignmentTransform.ty) / height
            if tx.isFinite, ty.isFinite, abs(tx) <= 0.95, abs(ty) <= 0.95 {
                regShift = (tx, ty)
            }
        }

        var updates: [TrackingUpdate] = []
        var shouldRekeyframe = false

        for (id, var anchor) in anchors where anchor.displayId == displayId && (anchor.state == .active || anchor.state == .offscreen) {
            if let shift = regShift {
                // Compute from `keyframeRect` (NOT incremental `lastRect`) to eliminate drift!
                let shifted = TrackingGeometry.shift(anchor.keyframeRect, dx: shift.dx, dy: shift.dy)
                let frameDeltaX = shifted.rect.x - anchor.lastRect.x
                let frameDeltaY = shifted.rect.y - anchor.lastRect.y
                anchor.mark = TrackingGeometry.shiftMark(anchor.mark, dx: frameDeltaX, dy: frameDeltaY)
                anchor.lastRect = shifted.rect
                anchor.offscreenEdge = shifted.offscreenEdge
                anchor.state = shifted.offscreenEdge == nil ? .active : .offscreen
                anchors[id] = anchor
                if TrackingGeometry.viewportShiftOverlap(dx: shift.dx, dy: shift.dy) < 0.50 {
                    shouldRekeyframe = true
                }
                updates.append(TrackingUpdate(
                    anchor: anchor,
                    deltaNormalized: CGVector(dx: frameDeltaX, dy: frameDeltaY),
                    strategy: .visionRegistration
                ))
                continue
            }

            // Tier 4: Per-target `VNTrackObjectRequest` fallback for independent/moving panes.
            if let objUpdate = trackObjectFallback(anchor: &anchor, keyframe: keyframe, current: currentBuffer) {
                anchors[id] = anchor
                updates.append(objUpdate)
            }
        }

        if shouldRekeyframe {
            replaceKeyframe(currentBuffer, for: displayId)
        }
        return updates
    }

    private func trackObjectFallback(
        anchor: inout TrackedAnchor,
        keyframe: CVPixelBuffer,
        current: CVPixelBuffer
    ) -> TrackingUpdate? {
        let seqHandler = sequenceHandlers[anchor.id] ?? {
            let h = VNSequenceRequestHandler()
            sequenceHandlers[anchor.id] = h
            return h
        }()
        let objRequest: VNTrackObjectRequest
        if let existing = objectRequests[anchor.id] {
            objRequest = existing
        } else {
            let visionBox = CoordinateMapper.normalizedToVisionRect(anchor.lastRect)
            let seed = VNDetectedObjectObservation(boundingBox: visionBox)
            let req = VNTrackObjectRequest(detectedObjectObservation: seed)
            req.trackingLevel = .accurate
            objectRequests[anchor.id] = req
            // Seed sequence handler once on the keyframe.
            _ = try? seqHandler.perform([req], on: keyframe)
            objRequest = req
        }
        guard (try? seqHandler.perform([objRequest], on: current)) != nil,
              let obs = objRequest.results?.first as? VNDetectedObjectObservation,
              obs.confidence >= 0.65,
              let normRect = CoordinateMapper.visionRectToNormalized(obs.boundingBox) else {
            anchor.state = .stale
            objectRequests.removeValue(forKey: anchor.id)
            sequenceHandlers.removeValue(forKey: anchor.id)
            return TrackingUpdate(anchor: anchor, deltaNormalized: .zero, strategy: .visionObject)
        }
        let dx = normRect.center.x - anchor.lastRect.center.x
        let dy = normRect.center.y - anchor.lastRect.center.y
        anchor.mark = TrackingGeometry.shiftMark(anchor.mark, dx: dx, dy: dy)
        anchor.lastRect = normRect
        anchor.offscreenEdge = nil
        anchor.state = .active
        objRequest.inputObservation = obs
        return TrackingUpdate(anchor: anchor, deltaNormalized: CGVector(dx: dx, dy: dy), strategy: .visionObject)
    }
}
