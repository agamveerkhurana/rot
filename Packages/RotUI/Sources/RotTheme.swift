import AppKit
import SwiftUI

/// Module marker preserved for existing imports.
public enum RotUIModule {}

/// Deterministic window z-order matrix fixing v1's `.screenSaver` > `.floating` inversion.
/// Higher rawValue always stacks above lower rawValue.
public enum RotWindowLevel: Int, CaseIterable, Comparable, Sendable {
    case settings = 0           // NSWindow.Level.normal
    case ambientGlow = 24       // NSWindow.Level.statusBar - 1
    case overlayWindow = 25     // NSWindow.Level.statusBar
    case lessonCard = 101       // NSWindow.Level.popUpMenu
    case notchPanel = 102       // NSWindow.Level.popUpMenu + 1
    case driveHUD = 103         // NSWindow.Level.popUpMenu + 2

    public static func < (lhs: RotWindowLevel, rhs: RotWindowLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var nsLevel: NSWindow.Level {
        NSWindow.Level(rawValue: rawValue)
    }

    public static var standardCollectionBehavior: NSWindow.CollectionBehavior {
        [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    }
}

public enum RotAppearance: String, CaseIterable, Identifiable, Sendable {
    case system
    case dark
    case light

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }
}

public enum RotDisplayStyle: String, CaseIterable, Identifiable, Sendable {
    case auto
    case dynamicNotch = "dynamic_notch"
    case floatingBar = "floating_bar"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .auto: "Auto (Notch on MacBook)"
        case .dynamicNotch: "Dynamic Notch"
        case .floatingBar: "Floating Bar"
        }
    }
}

/// Adaptive Light/Dark WCAG-verified color tokens unifying all Rot surfaces.
public enum RotColors {
    public static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua ? dark : light
        })
    }

    public static let inkPrimary = adaptive(
        light: NSColor(srgbRed: 0.071, green: 0.078, blue: 0.090, alpha: 1.0),
        dark: NSColor(srgbRed: 0.961, green: 0.969, blue: 0.980, alpha: 1.0)
    )

    public static let inkSecondary = adaptive(
        light: NSColor(srgbRed: 0.322, green: 0.353, blue: 0.400, alpha: 1.0),
        dark: NSColor(srgbRed: 0.667, green: 0.698, blue: 0.745, alpha: 1.0)
    )

    public static let inkTertiary = adaptive(
        light: NSColor(srgbRed: 0.478, green: 0.514, blue: 0.565, alpha: 1.0),
        dark: NSColor(srgbRed: 0.455, green: 0.494, blue: 0.549, alpha: 1.0)
    )

    public static let accentPrimary = adaptive(
        light: NSColor(srgbRed: 0.0, green: 0.400, blue: 1.0, alpha: 1.0),
        dark: NSColor(srgbRed: 0.369, green: 0.608, blue: 1.0, alpha: 1.0)
    )

    public static let irisViolet = adaptive(
        light: NSColor(srgbRed: 0.412, green: 0.314, blue: 0.961, alpha: 1.0),
        dark: NSColor(srgbRed: 0.561, green: 0.482, blue: 1.0, alpha: 1.0)
    )

    public static let irisCyan = adaptive(
        light: NSColor(srgbRed: 0.039, green: 0.612, blue: 0.878, alpha: 1.0),
        dark: NSColor(srgbRed: 0.286, green: 0.776, blue: 1.0, alpha: 1.0)
    )

    public static let statusListening = adaptive(
        light: NSColor(srgbRed: 0.878, green: 0.204, blue: 0.267, alpha: 1.0),
        dark: NSColor(srgbRed: 1.0, green: 0.369, blue: 0.424, alpha: 1.0)
    )

    public static let statusLocal = adaptive(
        light: NSColor(srgbRed: 0.020, green: 0.588, blue: 0.412, alpha: 1.0),
        dark: NSColor(srgbRed: 0.204, green: 0.827, blue: 0.600, alpha: 1.0)
    )

    public static let statusCloud = adaptive(
        light: NSColor(srgbRed: 0.145, green: 0.388, blue: 0.922, alpha: 1.0),
        dark: NSColor(srgbRed: 0.376, green: 0.647, blue: 0.980, alpha: 1.0)
    )

    public static let statusConfirm = adaptive(
        light: NSColor(srgbRed: 0.706, green: 0.325, blue: 0.035, alpha: 1.0),
        dark: NSColor(srgbRed: 0.984, green: 0.749, blue: 0.141, alpha: 1.0)
    )

    public static let statusDrive = adaptive(
        light: NSColor(srgbRed: 0.851, green: 0.467, blue: 0.024, alpha: 1.0),
        dark: NSColor(srgbRed: 1.0, green: 0.624, blue: 0.263, alpha: 1.0)
    )

    public static let statusError = adaptive(
        light: NSColor(srgbRed: 0.745, green: 0.071, blue: 0.235, alpha: 1.0),
        dark: NSColor(srgbRed: 0.984, green: 0.443, blue: 0.522, alpha: 1.0)
    )

    public static let overlayScrim = adaptive(
        light: NSColor.black.withAlphaComponent(0.18),
        dark: NSColor.black.withAlphaComponent(0.24)
    )

    public static let cardPlate = adaptive(
        light: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.76),
        dark: NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 0.62)
    )

    public static let cardSolid = adaptive(
        light: NSColor(srgbRed: 0.985, green: 0.988, blue: 0.992, alpha: 0.98),
        dark: NSColor(srgbRed: 0.110, green: 0.118, blue: 0.133, alpha: 0.98)
    )

    public static let rimTop = adaptive(
        light: NSColor.white.withAlphaComponent(0.70),
        dark: NSColor.white.withAlphaComponent(0.24)
    )

    public static let rimBottom = adaptive(
        light: NSColor.black.withAlphaComponent(0.12),
        dark: NSColor.white.withAlphaComponent(0.08)
    )

    public static let irisGradient = LinearGradient(
        colors: [irisViolet, irisCyan, accentPrimary],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    public static func calloutAccent(for token: String?) -> Color {
        switch token?.lowercased() {
        case "emerald", "green", "local": statusLocal
        case "amber", "orange", "yellow", "drive": statusDrive
        case "violet", "purple": irisViolet
        case "rose", "red", "pink", "error": statusError
        case "cyan": irisCyan
        default: LiveMetrics.blue
        }
    }
}

public enum RotType {
    public static let displayTitle = Font.system(size: 20, weight: .bold, design: .rounded)
    public static let barInput = Font.system(size: 14.5, weight: .regular)
    public static let cardBody = Font.system(size: 13.5, weight: .regular)
    public static let cardHeading = Font.system(size: 13.5, weight: .semibold)
    public static let captionOverlay = Font.system(size: 16, weight: .medium)
    public static let badgeLabel = Font.system(size: 12.5, weight: .semibold)
    public static let chip = Font.system(size: 12, weight: .medium)
    public static let keycap = Font.system(size: 10.5, weight: .medium, design: .monospaced)
}

public enum RotMotion {
    public static func snap(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.22, dampingFraction: 0.86)
    }

    public static func morph(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.34, dampingFraction: 0.78)
    }

    public static func glide(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.46, dampingFraction: 0.72)
    }

    public static func draw(reduceMotion: Bool, duration: Double = 0.36) -> Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: duration)
    }

    public static let exit: Animation = .easeOut(duration: 0.16)
}

public enum RotSurfaceKind: Sendable {
    case pill
    case card
    case drawer
    case notch
}

/// Adaptive glass material view: native Liquid Glass (`NSGlassEffectView`) on macOS 26+/27,
/// `NSVisualEffectView` vibrancy fallback on macOS 14.2–15, opaque surface when Reduce Transparency is on.
public struct RotGlassBackdrop: NSViewRepresentable {
    public let kind: RotSurfaceKind
    public let cornerRadius: CGFloat
    public let reduceTransparency: Bool

    public init(kind: RotSurfaceKind, cornerRadius: CGFloat, reduceTransparency: Bool = false) {
        self.kind = kind
        self.cornerRadius = cornerRadius
        self.reduceTransparency = reduceTransparency
    }

    public func makeNSView(context: Context) -> NSView {
        if kind == .notch {
            let v = NSView()
            v.wantsLayer = true
            v.layer?.backgroundColor = NSColor.black.cgColor
            return v
        }
        if reduceTransparency {
            let v = NSView()
            v.wantsLayer = true
            v.layer?.cornerRadius = cornerRadius
            v.layer?.cornerCurve = .continuous
            v.layer?.masksToBounds = true
            return v
        }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            return glass
        }
        #endif
        return makeVisualEffectFallback()
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        if kind == .notch {
            nsView.layer?.backgroundColor = NSColor.black.cgColor
            return
        }
        if reduceTransparency {
            let isDark = nsView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            nsView.layer?.backgroundColor = (
                isDark
                    ? NSColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 0.98)
                    : NSColor(srgbRed: 0.98, green: 0.985, blue: 0.99, alpha: 0.98)
            ).cgColor
            nsView.layer?.cornerRadius = cornerRadius
            nsView.layer?.cornerCurve = .continuous
            return
        }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), let glass = nsView as? NSGlassEffectView {
            glass.cornerRadius = cornerRadius
            return
        }
        #endif
        if let fx = nsView as? NSVisualEffectView {
            fx.material = material(for: kind)
            fx.layer?.cornerRadius = cornerRadius
        }
    }

    private func makeVisualEffectFallback() -> NSVisualEffectView {
        let fx = NSVisualEffectView()
        fx.material = material(for: kind)
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = cornerRadius
        fx.layer?.cornerCurve = .continuous
        fx.layer?.masksToBounds = true
        return fx
    }

    private func material(for kind: RotSurfaceKind) -> NSVisualEffectView.Material {
        switch kind {
        case .pill: .hudWindow
        case .card: .popover
        case .drawer: .sidebar
        case .notch: .hudWindow
        }
    }
}

public extension View {
    /// Unified Rot surface modifier with adaptive glass, content tint plate, specular rim, and elevation shadow.
    func rotSurface(_ kind: RotSurfaceKind, cornerRadius: CGFloat = 18, elevation: CGFloat = 18) -> some View {
        modifier(RotSurfaceModifier(kind: kind, cornerRadius: cornerRadius, elevation: elevation))
    }
}

private struct RotSurfaceModifier: ViewModifier {
    let kind: RotSurfaceKind
    let cornerRadius: CGFloat
    let elevation: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                ZStack {
                    RotGlassBackdrop(kind: kind, cornerRadius: cornerRadius, reduceTransparency: reduceTransparency)
                    if kind != .notch && !reduceTransparency {
                        shape.fill(RotColors.cardPlate)
                    }
                }
                .clipShape(shape)
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            kind == .notch ? .white.opacity(0.14) : RotColors.rimTop,
                            kind == .notch ? .white.opacity(0.05) : RotColors.rimBottom
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
            }
            .shadow(
                color: .black.opacity(colorScheme == .dark ? 0.44 : 0.18),
                radius: elevation,
                x: 0,
                y: elevation * 0.42
            )
    }
}

/// Concave top-shoulder notch silhouette fused smoothly to the MacBook camera housing.
public struct DynamicNotchShape: Shape {
    public var shoulderRadius: CGFloat
    public var bottomRadius: CGFloat

    public init(shoulderRadius: CGFloat = 10, bottomRadius: CGFloat = 20) {
        self.shoulderRadius = shoulderRadius
        self.bottomRadius = bottomRadius
    }

    public func path(in rect: CGRect) -> Path {
        let s = min(shoulderRadius, rect.height * 0.4, rect.width * 0.15)
        let b = min(bottomRadius, rect.height * 0.5, (rect.width - 2 * s) * 0.4)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.minX + s, y: rect.minY + s), control: CGPoint(x: rect.minX + s, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + s, y: rect.maxY - b))
        p.addQuadCurve(to: CGPoint(x: rect.minX + s + b, y: rect.maxY), control: CGPoint(x: rect.minX + s, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - s - b, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - s, y: rect.maxY - b), control: CGPoint(x: rect.maxX - s, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - s, y: rect.minY + s))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: rect.maxX - s, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

public struct KeycapBadge: View {
    public let label: String

    public init(_ label: String) {
        self.label = label
    }

    public var body: some View {
        Text(verbatim: label)
            .font(RotType.keycap)
            .foregroundStyle(RotColors.inkSecondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(.primary.opacity(0.14), lineWidth: 0.5)
            )
    }
}
