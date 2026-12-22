import CoreGraphics
import Foundation

public struct TurnID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static func new() -> TurnID {
        TurnID(rawValue: UUID().uuidString.lowercased())
    }

    public var description: String { rawValue }
}

/// Top-left normalized display coordinate strictly within [0, 1] x [0, 1].
public struct NormalizedPoint: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double

    public init?(x: Double, y: Double) {
        guard x.isFinite, y.isFinite, (0.0...1.0).contains(x), (0.0...1.0).contains(y) else {
            return nil
        }
        self.x = x
        self.y = y
    }

    public static func clamped(x: Double, y: Double) -> NormalizedPoint {
        let safeX = x.isFinite ? min(1.0, max(0.0, x)) : 0.0
        let safeY = y.isFinite ? min(1.0, max(0.0, y)) : 0.0
        return NormalizedPoint(uncheckedX: safeX, y: safeY)
    }

    private init(uncheckedX x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let x = try container.decode(Double.self, forKey: .x)
        let y = try container.decode(Double.self, forKey: .y)
        guard let point = NormalizedPoint(x: x, y: y) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "NormalizedPoint out of [0,1] bounds")
            )
        }
        self = point
    }

    private enum CodingKeys: String, CodingKey {
        case x, y
    }
}

/// Top-left normalized rectangle strictly within [0, 1] x [0, 1], enforcing x+w <= 1 and y+h <= 1.
public struct NormalizedRect: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    private static let epsilon = 1e-9

    public init?(x: Double, y: Double, width: Double, height: Double) {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite else { return nil }
        guard x >= 0.0, y >= 0.0, width >= 0.0, height >= 0.0 else { return nil }
        guard x + width <= 1.0 + Self.epsilon, y + height <= 1.0 + Self.epsilon else { return nil }
        self.x = min(1.0, x)
        self.y = min(1.0, y)
        self.width = min(1.0 - self.x, width)
        self.height = min(1.0 - self.y, height)
    }

    public static func clamped(x: Double, y: Double, width: Double, height: Double) -> NormalizedRect {
        let safeX = x.isFinite ? min(1.0, max(0.0, x)) : 0.0
        let safeY = y.isFinite ? min(1.0, max(0.0, y)) : 0.0
        let safeW = width.isFinite ? min(1.0 - safeX, max(0.0, width)) : 0.0
        let safeH = height.isFinite ? min(1.0 - safeY, max(0.0, height)) : 0.0
        return NormalizedRect(uncheckedX: safeX, y: safeY, width: safeW, height: safeH)
    }

    private init(uncheckedX x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var origin: NormalizedPoint {
        NormalizedPoint.clamped(x: x, y: y)
    }

    public var center: NormalizedPoint {
        NormalizedPoint.clamped(x: x + width / 2.0, y: y + height / 2.0)
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let x = try container.decode(Double.self, forKey: .x)
        let y = try container.decode(Double.self, forKey: .y)
        let width = try container.decode(Double.self, forKey: .width)
        let height = try container.decode(Double.self, forKey: .height)
        guard let rect = NormalizedRect(x: x, y: y, width: width, height: height) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "NormalizedRect violates [0,1] or x+w<=1, y+h<=1")
            )
        }
        self = rect
    }

    private enum CodingKeys: String, CodingKey {
        case x, y, width, height
    }
}

public struct PixelSize: Codable, Equatable, Hashable, Sendable {
    public let width: Int
    public let height: Int

    public init?(width: Int, height: Int) {
        guard width > 0, height > 0 else { return nil }
        self.width = width
        self.height = height
    }
}

/// Complete spatial identity attached to every screen capture and grounding call.
public struct CaptureEnvelope: Codable, Equatable, Sendable {
    public let displayId: CGDirectDisplayID
    public let logicalFrameCG: CGRect
    public let capturePixels: PixelSize
    public let backingScaleFactor: Double
    public let windowId: CGWindowID?
    public let windowTitleHash: Int?
    public let bundleId: String?
    public let capturedAt: Date

    public init(
        displayId: CGDirectDisplayID,
        logicalFrameCG: CGRect,
        capturePixels: PixelSize,
        backingScaleFactor: Double,
        windowId: CGWindowID? = nil,
        windowTitleHash: Int? = nil,
        bundleId: String? = nil,
        capturedAt: Date = Date()
    ) {
        self.displayId = displayId
        self.logicalFrameCG = logicalFrameCG
        self.capturePixels = capturePixels
        self.backingScaleFactor = backingScaleFactor
        self.windowId = windowId
        self.windowTitleHash = windowTitleHash
        self.bundleId = bundleId
        self.capturedAt = capturedAt
    }
}

/// Explicit, non-optional screen context policy — eliminates the v1 `nil` loophole.
public enum ScreenContextMode: String, Codable, CaseIterable, Sendable {
    case current
    case cached
    case off
}

public enum DrawMarkKind: String, Codable, Sendable {
    case point
    case arrow
    case box
    case circle
    case callout
    case stroke
    case spotlight
    case highlight
}

public struct DrawMark: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let turnId: TurnID
    public let displayId: CGDirectDisplayID
    public let kind: DrawMarkKind
    public let anchor: NormalizedPoint
    public let end: NormalizedPoint?
    public let rect: NormalizedRect?
    public let points: [NormalizedPoint]?
    public let label: String?
    public let colorToken: String?
    public let ttlSeconds: Double?
    public let confidence: Double?

    public init(
        id: String = UUID().uuidString.lowercased(),
        turnId: TurnID,
        displayId: CGDirectDisplayID,
        kind: DrawMarkKind,
        anchor: NormalizedPoint,
        end: NormalizedPoint? = nil,
        rect: NormalizedRect? = nil,
        points: [NormalizedPoint]? = nil,
        label: String? = nil,
        colorToken: String? = nil,
        ttlSeconds: Double? = nil,
        confidence: Double? = nil
    ) {
        self.id = id
        self.turnId = turnId
        self.displayId = displayId
        self.kind = kind
        self.anchor = anchor
        self.end = end
        self.rect = rect
        self.points = points
        self.label = label
        self.colorToken = colorToken
        self.ttlSeconds = ttlSeconds
        self.confidence = confidence
    }
}
