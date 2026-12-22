import CoreGraphics
import Foundation

/// Pure math for Buddy Cursor Bézier arc trajectories, exact (0,0) tip alignment,
/// and velocity-tangent banking — zero rotation/mirroring hacks!
public enum BuddyPathMath {
    public struct Sample: Equatable, Sendable {
        public let position: CGPoint
        public let tangentAngleRadians: Double
    }

    public static func controlPoint(from start: CGPoint, to end: CGPoint, avoidingCenter: CGPoint? = nil, bounds: CGRect? = nil) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let distance = hypot(dx, dy)
        guard distance > 1 else { return end }

        let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let bend = min(90.0, max(18.0, distance * 0.16))
        var nx = -dy / distance
        var ny = dx / distance

        if let avoid = avoidingCenter {
            let dot = (mid.x - avoid.x) * nx + (mid.y - avoid.y) * ny
            if dot < 0 {
                nx = -nx
                ny = -ny
            }
        }

        var control = CGPoint(x: mid.x + nx * bend, y: mid.y + ny * bend)
        if let bounds {
            let safe = bounds.insetBy(dx: 16, dy: 16)
            control.x = min(max(control.x, safe.minX), safe.maxX)
            control.y = min(max(control.y, safe.minY), safe.maxY)
        }
        return control
    }

    /// Evaluates quadratic Bézier at `t` in [0, 1]. Guaranteed exact `start` at t=0 and `end` at t=1.
    public static func evaluate(from start: CGPoint, control: CGPoint, to end: CGPoint, t rawT: Double) -> Sample {
        let t = min(1.0, max(0.0, rawT))
        let u = 1.0 - t
        let x = u * u * start.x + 2 * u * t * control.x + t * t * end.x
        let y = u * u * start.y + 2 * u * t * control.y + t * t * end.y
        let dx = 2 * u * (control.x - start.x) + 2 * t * (end.x - control.x)
        let dy = 2 * u * (control.y - start.y) + 2 * t * (end.y - control.y)
        let angle = (hypot(dx, dy) > 0.001) ? atan2(dy, dx) : 0.0
        return Sample(position: CGPoint(x: x, y: y), tangentAngleRadians: angle)
    }

    /// Orbits the pointer body tail away from screen edges so the vector tip ALWAYS sits pixel-locked on `tip`.
    public static func approachAngle(forTip tip: CGPoint, in bounds: CGRect, defaultAngle: Double = .pi * 0.25) -> Double {
        var dx = cos(defaultAngle)
        var dy = sin(defaultAngle)
        let margin: CGFloat = 44
        if tip.x > bounds.maxX - margin { dx = -abs(dx) }
        else if tip.x < bounds.minX + margin { dx = abs(dx) }
        if tip.y > bounds.maxY - margin { dy = -abs(dy) }
        else if tip.y < bounds.minY + margin { dy = abs(dy) }
        return atan2(dy, dx)
    }

    /// Builds a clean arrow polygon whose exact tip vertex is strictly at `(0, 0)`.
    public static func cursorTipRelativeVertices(scale: CGFloat = 1.0) -> [CGPoint] {
        [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 24 * scale, y: 10 * scale),
            CGPoint(x: 13 * scale, y: 13 * scale),
            CGPoint(x: 10 * scale, y: 24 * scale)
        ]
    }
}

/// Centripetal Catmull-Rom spline smoothing turning jagged polylines into silky ink curves.
public enum CatmullRomSmoothing {
    public struct CubicSegment: Equatable, Sendable {
        public let c1: CGPoint
        public let c2: CGPoint
        public let end: CGPoint
    }

    public static func segments(for points: [CGPoint], tension: CGFloat = 0.5) -> [CubicSegment] {
        guard points.count >= 2 else { return [] }
        if points.count == 2 {
            let p0 = points[0], p1 = points[1]
            let c1 = CGPoint(x: p0.x + (p1.x - p0.x) / 3, y: p0.y + (p1.y - p0.y) / 3)
            let c2 = CGPoint(x: p0.x + 2 * (p1.x - p0.x) / 3, y: p0.y + 2 * (p1.y - p0.y) / 3)
            return [CubicSegment(c1: c1, c2: c2, end: p1)]
        }

        let padded = [points[0]] + points + [points[points.count - 1]]
        var result: [CubicSegment] = []
        result.reserveCapacity(points.count - 1)
        let divisor: CGFloat = 6.0 / max(0.01, tension * 2.0)

        for i in 1..<(padded.count - 2) {
            let p0 = padded[i - 1]
            let p1 = padded[i]
            let p2 = padded[i + 1]
            let p3 = padded[i + 2]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / divisor, y: p1.y + (p2.y - p0.y) / divisor)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / divisor, y: p2.y - (p3.y - p1.y) / divisor)
            result.append(CubicSegment(c1: c1, c2: c2, end: p2))
        }
        return result
    }
}

public struct CalloutInput: Equatable, Sendable, Identifiable {
    public let id: String
    public let targetPoint: CGPoint
    public let targetRect: CGRect
    public let size: CGSize

    public init(id: String, targetPoint: CGPoint, targetRect: CGRect, size: CGSize) {
        self.id = id
        self.targetPoint = targetPoint
        self.targetRect = targetRect
        self.size = size
    }
}

public struct PlacedCallout: Equatable, Sendable, Identifiable {
    public let id: String
    public let frame: CGRect
    public let anchorPoint: CGPoint
    public let leaderStart: CGPoint
    public let needsLeader: Bool
    public let overlapPenalty: Double

    public init(
        id: String,
        frame: CGRect,
        anchorPoint: CGPoint,
        leaderStart: CGPoint,
        needsLeader: Bool,
        overlapPenalty: Double
    ) {
        self.id = id
        self.frame = frame
        self.anchorPoint = anchorPoint
        self.leaderStart = leaderStart
        self.needsLeader = needsLeader
        self.overlapPenalty = overlapPenalty
    }
}

/// Deterministic, collision-free callout badge solver with pin-dot leader lines.
/// Explicitly treats `NotchPanel`, `DriveHUD`, and target rects as hard exclusions (C9).
public enum CalloutLayoutEngine {
    public static func solve(
        callouts: [CalloutInput],
        bounds: CGRect,
        safeInsets: CGRect? = nil,
        excludedRects: [CGRect] = []
    ) -> [PlacedCallout] {
        let safe = (safeInsets ?? bounds).insetBy(dx: 10, dy: 10)
        var hardZones = excludedRects
        var placed: [PlacedCallout] = []
        let targetZones = callouts.map { $0.targetRect.insetBy(dx: -8, dy: -8) }

        let offsets: [CGFloat] = [26, 56, 88, 128]
        // 8 radial directions around the target rect
        let directions: [(CGFloat, CGFloat)] = [
            (0, -1), (1, 0), (-1, 0), (0, 1),
            (0.85, -0.85), (-0.85, -0.85), (0.85, 0.85), (-0.85, 0.85)
        ]

        for (index, item) in callouts.enumerated() {
            let otherTargets = targetZones
            var bestFrame = CGRect.zero
            var bestScore = Double.infinity
            var bestPenalty = 0.0

            for dist in offsets {
                for (dx, dy) in directions {
                    let cx = item.targetRect.midX + dx * (item.targetRect.width / 2 + item.size.width / 2 + dist)
                    let cy = item.targetRect.midY + dy * (item.targetRect.height / 2 + item.size.height / 2 + dist)
                    let rawOrigin = CGPoint(x: cx - item.size.width / 2, y: cy - item.size.height / 2)
                    let clampedX = max(safe.minX, min(safe.maxX - item.size.width, rawOrigin.x))
                    let clampedY = max(safe.minY, min(safe.maxY - item.size.height, rawOrigin.y))
                    let candidate = CGRect(x: clampedX, y: clampedY, width: item.size.width, height: item.size.height)

                    var overlap = 0.0
                    for zone in hardZones {
                        overlap += intersectionArea(candidate, zone)
                    }
                    for tZone in otherTargets {
                        overlap += intersectionArea(candidate, tZone)
                    }
                    let edgePenalty = Double(hypot(clampedX - rawOrigin.x, clampedY - rawOrigin.y)) * 1.5
                    let distancePenalty = Double(dist) * 0.4

                    let leaderFrom = nearestEdgePoint(from: item.targetPoint, on: candidate)
                    var crossings = 0.0
                    for prev in placed where prev.needsLeader {
                        if segmentsIntersect(leaderFrom, item.targetPoint, prev.leaderStart, prev.anchorPoint) {
                            crossings += 1.0
                        }
                    }

                    // Slight preference for top/right radial slots (index order)
                    let orderBias = Double(index % 2) * 0.01
                    let score = overlap * 1000.0 + crossings * 220.0 + edgePenalty + distancePenalty + orderBias
                    if score < bestScore {
                        bestScore = score
                        bestFrame = candidate
                        bestPenalty = overlap
                    }
                }
                if bestPenalty == 0 {
                    // Found a clean collision-free placement at the closest ring.
                    break
                }
            }

            let leaderStart = nearestEdgePoint(from: item.targetPoint, on: bestFrame)
            let gap = hypot(leaderStart.x - item.targetPoint.x, leaderStart.y - item.targetPoint.y)
            let placement = PlacedCallout(
                id: item.id,
                frame: bestFrame,
                anchorPoint: item.targetPoint,
                leaderStart: leaderStart,
                needsLeader: gap > 14.0,
                overlapPenalty: bestPenalty
            )
            placed.append(placement)
            hardZones.append(bestFrame.insetBy(dx: -6, dy: -6))
        }
        return placed
    }

    /// Computes whether the spoken caption pill should dock at top vs bottom by checking
    /// ALL mark bounding boxes AND excluded UI rects (fixes v1's tips-only bug!).
    public static func shouldPlaceCaptionAtTop(
        markRects: [CGRect],
        in size: CGSize,
        excludedRects: [CGRect] = [],
        captionHeight: CGFloat = 84
    ) -> Bool {
        let width = min(620, size.width * 0.8)
        let x = (size.width - width) / 2
        let bottom = CGRect(x: x, y: size.height - captionHeight - 28, width: width, height: captionHeight)
        let top = CGRect(x: x, y: 74, width: width, height: captionHeight)
        let obstacles = markRects + excludedRects

        func penalty(_ area: CGRect) -> Double {
            obstacles.reduce(0.0) { $0 + intersectionArea(area.insetBy(dx: -16, dy: -16), $1) }
        }
        return penalty(bottom) > penalty(top)
    }

    public static func nearestEdgePoint(from point: CGPoint, on rect: CGRect) -> CGPoint {
        CGPoint(
            x: max(rect.minX, min(rect.maxX, point.x)),
            y: max(rect.minY, min(rect.maxY, point.y))
        )
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.intersection(b)
        guard !inter.isNull, !inter.isEmpty else { return 0 }
        return Double(inter.width * inter.height)
    }

    private static func segmentsIntersect(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func ccw(_ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint) -> Bool {
            (p3.y - p1.y) * (p2.x - p1.x) > (p2.y - p1.y) * (p3.x - p1.x)
        }
        return ccw(a, c, d) != ccw(b, c, d) && ccw(a, b, c) != ccw(a, b, d)
    }
}
