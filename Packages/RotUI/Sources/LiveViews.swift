import AppKit
import RotCore
import SwiftUI

enum LiveMetrics {
    static let orb: CGFloat = 62
    static let pill: CGFloat = 32
    static let margin: CGFloat = 36
    static let replySize: CGFloat = 22
    static let replyWidth: CGFloat = 520
    static let blue = Color(red: 0.04, green: 0.42, blue: 1)
    static let ink = Color(red: 0.11, green: 0.11, blue: 0.12)
}

extension EnvironmentValues {
    /// Set when drawing a still picture: system materials and AppKit controls can't be photographed.
    @Entry var liveStill = false
}

/// Fills the window and reports the size its content wants.
struct LiveRootView: View {
    @ObservedObject var model: LiveViewModel
    var onSize: (CGSize) -> Void = { _ in }
    var onDrag: () -> Void = {}
    var onDrop: () -> Bool = { false }

    var body: some View {
        LiveStackView(model: model, onDrag: onDrag, onDrop: onDrop)
            .fixedSize()
            .onGeometryChange(for: CGSize.self, of: \.size) { onSize($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.dock.alignment)
    }
}

/// Emblem, status pill, and whatever is being said below them.
struct LiveStackView: View {
    @ObservedObject var model: LiveViewModel
    var onDrag: () -> Void = {}
    var onDrop: () -> Bool = { false }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var spring: Animation { reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.42, dampingFraction: 0.8) }

    private enum Slot: Equatable { case consent, error, speech, none }
    private var slot: Slot {
        if model.consent != nil { return .consent }
        if model.error != nil { return .error }
        if !model.partial.isEmpty || model.caption != nil || (!model.reply.isEmpty && !model.replyFaded) { return .speech }
        return .none
    }

    private var column: HorizontalAlignment {
        switch model.dock {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }

    var body: some View {
        VStack(alignment: column, spacing: 30) {
            VStack(spacing: -5) {
                emblem.zIndex(1)
                LivePill(model: model)
            }
            .frame(minWidth: LiveDock.inset * 2 - LiveMetrics.margin * 2)
            Group {
                switch slot {
                case .consent: if let request = model.consent { LiveConsentCard(model: model, request: request).id(request.id) }
                case .error: if let error = model.error { LiveErrorCard(model: model, error: error) }
                case .speech: LiveBubble(model: model)
                case .none: EmptyView()
                }
            }
            .transition(reduceMotion ? .opacity : .scale(scale: 0.9, anchor: .top).combined(with: .opacity))
        }
        .padding(.horizontal, LiveMetrics.margin)
        .padding(.top, 6)
        .padding(.bottom, 44)
        .animation(spring, value: slot)
        .animation(spring, value: model.phase)
        .animation(spring, value: model.isTyping)
        .animation(spring, value: model.reply)
        .animation(spring, value: model.partial)
        .animation(spring, value: model.caption?.text)
        .animation(spring, value: model.replyStyle)
    }

    private var emblem: some View {
        LiveOrb(phase: model.phase, level: model.level)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in onDrag() }
                .onEnded { _ in if !onDrop(), model.consent == nil { model.isTyping.toggle() } })
            .accessibilityElement()
            .accessibilityLabel("Rot")
            .accessibilityHint("Type to Rot. Drag to move.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.isTyping.toggle() }
    }
}

// MARK: - Emblem

/// A soft, slightly irregular drop of liquid that never quite holds still.
struct LiveBlob: Shape {
    var time: Double
    var swell: Double

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2 / 1.06
        let points = (0..<72).map { i -> CGPoint in
            let a = Double(i) / 72 * 2 * .pi
            let wave = 0.028 * sin(5 * a + time * 0.9) + 0.012 * sin(3 * a - time * 0.7 + 1) + 0.02 * sin(2 * a + time * 0.5 + 2)
            let r = radius * (1 + wave * (1 + swell * 0.8))
            return CGPoint(x: center.x + r * cos(a), y: center.y + r * sin(a))
        }
        var path = Path()
        path.addLines(points)
        path.closeSubpath()
        return path
    }
}

struct LiveOrb: View {
    let phase: LivePhase
    let level: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.liveStill) private var still

    private var busy: Bool { phase == .thinking || phase == .working }

    var body: some View {
        if reduceMotion || still {
            drop(at: 1.4)
        } else {
            TimelineView(.animation(minimumInterval: 1 / 30)) { drop(at: $0.date.timeIntervalSinceReferenceDate) }
        }
    }

    private func drop(at time: Double) -> some View {
        let heard = phase == .listening ? min(1, max(0, level)) : 0
        let shape = LiveBlob(time: time * (busy ? 2.2 : 1), swell: heard)
        let size = LiveMetrics.orb
        return ZStack {
            shape.fill(RadialGradient(
                colors: [Color(red: 0.66, green: 0.91, blue: 1), Color(red: 0.34, green: 0.72, blue: 1), Color(red: 0.12, green: 0.44, blue: 0.98)],
                center: UnitPoint(x: 0.34, y: 0.26), startRadius: 0, endRadius: size * 0.82))
            // A second, deeper body of liquid turning inside the first.
            Circle()
                .fill(Color(red: 0.1, green: 0.34, blue: 0.95).opacity(0.5))
                .frame(width: size * 0.56)
                .offset(x: size * 0.16 * cos(time * 0.5), y: size * 0.2 + size * 0.06 * sin(time * 0.7))
                .blur(radius: 13)
                .clipShape(shape)
            if busy {
                shape.fill(AngularGradient(colors: [.clear, .white.opacity(0.75), .clear, .clear], center: .center,
                                           angle: .degrees(time * 150)))
                    .blur(radius: 4)
                    .clipShape(shape)
            }
            Ellipse()
                .fill(.white.opacity(0.7))
                .frame(width: size * 0.42, height: size * 0.2)
                .rotationEffect(.degrees(-32))
                .offset(x: -size * 0.16, y: -size * 0.24)
                .blur(radius: 4.5)
            shape.stroke(LinearGradient(colors: [.white.opacity(0.95), .white.opacity(0.15), .white.opacity(0.6)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 2)
                .blur(radius: 0.8)
                .clipShape(shape)
            if contrast == .increased { shape.stroke(LiveMetrics.ink, lineWidth: 1) }
            BuddyCursorShape()
                .fill(Color(red: 0.03, green: 0.14, blue: 0.34))
                .overlay(BuddyCursorShape().stroke(Color(red: 0.03, green: 0.14, blue: 0.34), style: StrokeStyle(lineWidth: 3.5, lineJoin: .round)))
                .frame(width: 21, height: 21)
                .offset(x: 1.5, y: 1.5)
        }
        .frame(width: size, height: size)
        .scaleEffect(1 + heard * 0.14 + (reduceMotion ? 0 : 0.018 * sin(time * 1.6)))
        .saturation(phase == .paused ? 0.25 : 1)
        .shadow(color: Color(red: 0.1, green: 0.45, blue: 1).opacity(0.35 + heard * 0.3), radius: 9 + heard * 6, y: 3)
        .animation(.easeOut(duration: 0.12), value: heard)
    }
}

// MARK: - Pill

/// Light frosted glass on any wallpaper.
struct LiveFrost: View {
    let radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.liveStill) private var still

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let solid = reduceTransparency || contrast == .increased
        ZStack {
            if !solid && !still { LiveBlur(radius: radius) }
            shape.fill(Color(white: 0.97).opacity(solid ? 1 : still ? 0.76 : 0.55))
            shape.strokeBorder(contrast == .increased ? LiveMetrics.ink : .white.opacity(0.75), lineWidth: 1)
            shape.stroke(.black.opacity(0.07), lineWidth: 0.5)
        }
        .compositingGroup()
        .shadow(color: .black.opacity(0.14), radius: 11, y: 5)
        .shadow(color: .black.opacity(0.08), radius: 1, y: 0.5)
    }
}

private struct LiveBlur: NSViewRepresentable {
    let radius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .aqua)
        return view
    }

    // Only a mask image rounds a behind-window blur.
    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        let side = radius * 2 + 1
        let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { [radius] rect in
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        mask.resizingMode = .stretch
        view.maskImage = mask
    }
}

struct LivePill: View {
    @ObservedObject var model: LiveViewModel
    @FocusState private var focused: Bool
    @Environment(\.liveStill) private var still

    var body: some View {
        HStack(spacing: model.isTyping ? 9 : 13) {
            if model.isTyping {
                field
                Button { model.onToggleMute?() } label: {
                    Image(systemName: model.phase == .muted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(model.phase == .muted ? LiveMetrics.ink.opacity(0.45) : LiveMetrics.ink)
                        .frame(width: 24, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(LivePress())
                .accessibilityLabel(model.phase == .muted ? "Unmute microphone" : "Mute microphone")
            } else {
                Text(verbatim: model.phase.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(LiveMetrics.ink)
                    .contentTransition(.opacity)
                    .fixedSize()
                    .contentShape(Rectangle())
                    .onTapGesture { if model.consent == nil { model.isTyping = true } }
                    .accessibilityLabel("Rot: \(model.phase.title)")
            }
            Button { model.onStop?() } label: {
                ZStack {
                    Circle().fill(.black)
                    RoundedRectangle(cornerRadius: 1.8, style: .continuous).fill(.white).frame(width: 7, height: 7)
                }
                .frame(width: 20, height: 20)
                .padding(6)
                .contentShape(Circle())
            }
            .buttonStyle(LivePress())
            .padding(-6)
            .accessibilityLabel("Stop")
            .help("Stop")
        }
        .padding(.leading, model.isTyping ? 16 : 13)
        .padding(.trailing, model.isTyping ? 9 : 6)
        .frame(height: model.isTyping ? 40 : LiveMetrics.pill)
        .background(LiveFrost(radius: (model.isTyping ? 40 : LiveMetrics.pill) / 2))
        .environment(\.colorScheme, .light)
    }

    @ViewBuilder private var field: some View {
        let prompt = Text("Type to Rot").foregroundStyle(LiveMetrics.ink.opacity(0.45))
        Group {
            if still {
                (model.draft.isEmpty ? prompt : Text(verbatim: model.draft).foregroundStyle(LiveMetrics.ink))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("Type to Rot", text: $model.draft, prompt: prompt)
                    .textFieldStyle(.plain)
                    .foregroundStyle(LiveMetrics.ink)
                    .focused($focused)
                    .onSubmit {
                        model.submit()
                        focused = true
                    }
                    .task {
                        // The window has to be key before the field can take focus.
                        try? await Task.sleep(for: .milliseconds(60))
                        focused = true
                    }
            }
        }
        .font(.system(size: 15))
        .frame(width: 270)
    }
}

struct LivePress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

// MARK: - Speech

/// The words being heard, quietly; then the reply in solid black.
struct LiveBubble: View {
    /// Words light up as they are heard.
    static func karaoke(_ caption: LiveCaption, ink: Color) -> Text {
        var line = AttributedString(), count = 0
        var rest = Substring(caption.text)
        while !rest.isEmpty {
            let gap = rest.prefix { $0.isWhitespace }
            rest = rest.dropFirst(gap.count)
            let word = rest.prefix { !$0.isWhitespace }
            rest = rest.dropFirst(word.count)
            var piece = AttributedString(String(gap + word))
            piece.foregroundColor = ink.opacity(count < caption.spoken ? 1 : 0.38)
            line += piece
            if !word.isEmpty { count += 1 }
        }
        return Text(line)
    }

    @ObservedObject var model: LiveViewModel
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.liveStill) private var still

    private var hearing: Bool { !model.partial.isEmpty }

    var body: some View {
        let scale = hearing ? 0.86 : model.replyStyle.scale
        let size = LiveMetrics.replySize * scale
        // Only the latest words matter while someone is still talking.
        let caption = hearing ? nil : model.caption
        let text = hearing ? Self.tail(model.partial) : caption?.text ?? model.reply
        let padding = CGSize(width: size * 1.1, height: size * (0.3 + 0.18 * min(scale, 2)))
        let widest = min(900, LiveMetrics.replyWidth + (scale - 1) * 220) - padding.width * 2
        let font = NSFont.systemFont(ofSize: size)
        let bounds = (text as NSString).boundingRect(with: CGSize(width: widest, height: .greatestFiniteMagnitude),
                                                     options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        let line = ceil(font.ascender - font.descender + font.leading)
        let width = min(widest, ceil(bounds.width) + 2)
        let long = bounds.height > line * 6.5
        let background = (hearing ? nil : Color.live(model.replyStyle.background)) ?? .black
        let lightBackground = !hearing && NSColor.live(model.replyStyle.background).map(\.isLight) == true
        let ink = (hearing ? nil : Color.live(model.replyStyle.color)) ?? (lightBackground ? .black : .white)
        let words = (caption.map { Self.karaoke($0, ink: ink) } ?? Text(verbatim: text))
            .font(.system(size: size))
            .foregroundStyle(ink.opacity(hearing ? 0.92 : 1))
            .multilineTextAlignment(long || text.count > 90 ? .leading : .center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: width)
            .contentTransition(.opacity)
        // One line is a true capsule; a paragraph keeps gentler corners.
        let single = bounds.height < line * 1.5
        let shape = RoundedRectangle(cornerRadius: single ? line / 2 + padding.height : min(30, size * 1.2), style: single ? .circular : .continuous)
        Group {
            if !long {
                words
            } else {
                Group {
                    if still { words.frame(height: line * 6, alignment: .top).clipped() }
                    else { ScrollView { words }.frame(height: line * 6).environment(\.colorScheme, .dark) }
                }
                // The last line fades to say there is more below.
                .mask(LinearGradient(stops: [.init(color: .black, location: 0.82), .init(color: .black.opacity(0.15), location: 1)],
                                     startPoint: .top, endPoint: .bottom))
            }
        }
        .padding(.horizontal, padding.width)
        .padding(.vertical, padding.height)
        .background {
            ZStack {
                shape.fill(background.opacity(hearing && contrast != .increased ? 0.66 : 1))
                shape.strokeBorder(.white.opacity(contrast == .increased ? 0.8 : 0.13), lineWidth: 1)
            }
            .compositingGroup()
            .shadow(color: .black.opacity(hearing ? 0.1 : 0.22), radius: 16, y: 8)
        }
        .contentShape(shape)
        .onHover { model.replyHovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(hearing ? "Heard: \(model.partial)" : "Rot says: \(model.caption?.text ?? model.reply)")
    }

    static func tail(_ text: String) -> String {
        guard text.count > 84 else { return text }
        let end = text.suffix(84)
        return "…" + end.drop(while: { !$0.isWhitespace }).drop(while: \.isWhitespace)
    }
}

extension NSColor {
    /// A colour name or #rgb / #rrggbb, as the model writes them.
    static func live(_ value: String?) -> NSColor? {
        guard let value = value?.trimmingCharacters(in: .whitespaces).lowercased(), !value.isEmpty else { return nil }
        let names: [String: NSColor] = [
            "red": .systemRed, "orange": .systemOrange, "yellow": .systemYellow, "green": .systemGreen, "mint": .systemMint,
            "teal": .systemTeal, "cyan": .systemCyan, "blue": .systemBlue, "indigo": .systemIndigo, "purple": .systemPurple,
            "violet": .systemPurple, "pink": .systemPink, "brown": .systemBrown, "gray": .systemGray, "grey": .systemGray,
            "white": .white, "black": .black, "gold": NSColor(srgbRed: 1, green: 0.8, blue: 0.2, alpha: 1)
        ]
        if let named = names[value] { return named }
        var hex = value.hasPrefix("#") ? String(value.dropFirst()) : ""
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, let n = Int(hex, radix: 16) else { return nil }
        return NSColor(srgbRed: Double(n >> 16) / 255, green: Double(n >> 8 & 255) / 255, blue: Double(n & 255) / 255, alpha: 1)
    }

    var isLight: Bool {
        guard let c = usingColorSpace(.sRGB) else { return false }
        return 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent > 0.6
    }
}

extension Color {
    static func live(_ value: String?) -> Color? { NSColor.live(value).map(Color.init(nsColor:)) }
}

// MARK: - Cards

extension View {
    /// The white card shared by questions, errors and notes.
    func liveCard(radius: CGFloat = 20, shadow: Bool = true) -> some View {
        modifier(LiveCardSurface(radius: radius, shadow: shadow))
    }
}

private struct LiveCardSurface: ViewModifier {
    let radius: CGFloat
    let shadow: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                ZStack {
                    shape.fill(.white)
                    shape.strokeBorder(.black.opacity(contrast == .increased ? 0.8 : 0.09), lineWidth: 1)
                }
                .compositingGroup()
                .shadow(color: .black.opacity(shadow ? 0.18 : 0), radius: 18, y: 9)
            }
            .environment(\.colorScheme, .light)
    }
}

/// What a confirm card says, in plain words.
struct LiveConsentWords: Equatable {
    let action: String
    let title: String
    let what: String
    let place: String

    init(_ request: ConsentRequest) {
        let said = request.sharingDetails?.operation ?? request.payloadSummary
        // The words before any quoted or typed text name the action; the text itself must not.
        let intent = said.components(separatedBy: " — ")[0].components(separatedBy: CharacterSet(charactersIn: "“\""))[0]
        let words = Set(intent.lowercased().components(separatedBy: CharacterSet.letters.inverted))
        let verbs: [(String, [String])] = [
            ("Delete", ["delete", "remove", "trash", "erase"]), ("Buy", ["buy", "purchase", "pay", "checkout", "order"]),
            ("Send", ["send", "email", "reply", "message"]), ("Post", ["post", "publish", "tweet"]),
            ("Search", ["search"]), ("Share", ["share", "upload"])
        ]
        action = verbs.first { !words.isDisjoint(with: $0.1) }?.0 ?? (request.kind == .cloudShare ? "Share" : "Continue")
        title = action == "Continue" ? "Continue?" : "\(action) this?"
        what = said
        place = NSWorkspace.shared.urlForApplication(withBundleIdentifier: request.destination)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? request.destination
    }
}

struct LiveConsentCard: View {
    @ObservedObject var model: LiveViewModel
    let request: ConsentRequest

    private var also: [(String, String)] {
        var lines: [(String, String)] = []
        if request.includesScreen { lines.append(("display", "A picture of your screen")) }
        if let details = request.sharingDetails {
            if !details.files.isEmpty { lines.append(("doc", details.files.joined(separator: ", "))) }
            if !details.memory.isEmpty { lines.append(("brain", details.memory.joined(separator: ", "))) }
            if !details.context.isEmpty { lines.append(("text.bubble", details.context.joined(separator: ", "))) }
        }
        return lines
    }

    var body: some View {
        let words = LiveConsentWords(request)
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: words.title).font(.system(size: 17, weight: .semibold))
            Text(verbatim: words.what)
                .font(.system(size: 15))
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 5) {
                line("arrow.up.right", words.place)
                ForEach(also, id: \.0) { line($0.0, $0.1) }
            }
            .padding(.top, 12)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                button("Don’t", primary: false) { model.answer(.deny) }
                // Nothing can be approved that could not be shown.
                if request.hasDisclosure { button(words.action, primary: true) { model.answer(.allowOnce) } }
            }
            .padding(.top, 18)
        }
        .foregroundStyle(LiveMetrics.ink)
        .padding(20)
        .frame(width: 360, alignment: .leading)
        .liveCard(radius: 24)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rot is asking: \(words.title)")
    }

    private func line(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium)).frame(width: 15)
            Text(verbatim: text).font(.system(size: 13)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(LiveMetrics.ink.opacity(0.62))
    }

    private func button(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(primary ? .white : LiveMetrics.ink)
                .padding(.horizontal, 18)
                .frame(minWidth: 82, minHeight: 34)
                .background(primary ? Color.black : Color.black.opacity(0.07), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(LivePress())
    }
}

struct LiveErrorCard: View {
    @ObservedObject var model: LiveViewModel
    let error: AppError

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 18)).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: error.userMessage).font(.system(size: 15, weight: .medium))
                if let action = error.suggestedAction {
                    Text(verbatim: action).font(.system(size: 13)).foregroundStyle(LiveMetrics.ink.opacity(0.62))
                    if action.contains("Settings") {
                        Button { model.onOpenSettings?() } label: {
                            Text("Open Settings")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(height: 28)
                                .background(.black, in: Capsule())
                        }
                        .buttonStyle(LivePress())
                        .padding(.top, 7)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { model.error = nil } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(LiveMetrics.ink.opacity(0.45))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(LivePress())
            .accessibilityLabel("Dismiss")
        }
        .foregroundStyle(LiveMetrics.ink)
        .padding(16)
        .frame(width: 360)
        .liveCard()
    }
}
