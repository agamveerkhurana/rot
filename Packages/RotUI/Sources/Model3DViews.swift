import AppKit
import RotCore
import SwiftUI

struct Model3DLabel: Equatable, Identifiable {
    let id: String
    let text: String
    var rect: CGRect
    var anchor: CGPoint
}

struct Model3DCardInfo: Equatable {
    let title: String
    let text: String
    let index: Int
    let count: Int
}

/// Everything drawn around the object, with its place in the panel (top-left origin).
struct Model3DChromeState: Equatable {
    var size = CGSize(width: 560, height: 520)
    var title = ""
    var pill = CGRect.zero
    var closeButton = CGRect.zero
    var closeShown = false
    var status: String?
    var statusRect = CGRect.zero
    var isProblem = false
    var isBuilding = false
    var placeholder = false
    var card: Model3DCardInfo?
    var cardRect = CGRect.zero
    var tourButton = CGRect.zero
    var tourCount = 0
    var labels: [Model3DLabel] = []

    var controls: [CGRect] {
        [pill, closeButton, status == nil ? .zero : statusRect, card == nil ? .zero : cardRect, tourButton] + labels.map(\.rect)
    }
}

enum Model3DLayout {
    static let cardWidth: CGFloat = 340
    static let textSize: CGFloat = 13.5
    static let labelHeight: CGFloat = 24

    static func width(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width)
    }

    static func textHeight(_ text: String, width: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: textSize)
        let line = ceil(font.ascender - font.descender + font.leading) + 1
        let bounds = (text as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                     options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return min(5, max(1, (bounds.height / line).rounded(.up))) * line
    }

    /// The pill, status, card and tour button for this state.
    static func frames(_ state: inout Model3DChromeState) {
        let size = state.size
        let spinner: CGFloat = state.isBuilding ? 20 : 0
        let pillWidth = min(size.width - 80, width(state.title, 13, .semibold) + 30 + spinner)
        state.pill = CGRect(x: (size.width - pillWidth) / 2, y: 8, width: pillWidth, height: LiveMetrics.pill)
        state.closeButton = CGRect(x: state.pill.maxX + 8, y: state.pill.midY - 12, width: 24, height: 24)
        if let status = state.status {
            let wide = min(size.width - 40, width(status, 12, .medium) + 26 + (state.isProblem ? 18 : 0))
            state.statusRect = CGRect(x: (size.width - wide) / 2, y: state.pill.maxY + 6, width: wide, height: 24)
        } else {
            state.statusRect = .zero
        }
        if let card = state.card {
            let wide = min(cardWidth, size.width - 24)
            let tall = 14 + 19 + 5 + textHeight(card.text, width: wide - 34) + 12 + 28 + 12
            state.cardRect = CGRect(x: (size.width - wide) / 2, y: size.height - tall - 10, width: wide, height: tall)
        } else {
            state.cardRect = .zero
        }
        if state.card == nil, state.tourCount > 0 {
            let wide = width("Take the tour · \(state.tourCount) steps", 12.5, .semibold) + 42
            state.tourButton = CGRect(x: (size.width - wide) / 2, y: size.height - 40, width: wide, height: 30)
        } else {
            state.tourButton = .zero
        }
    }

    /// Where the object should sit, as fractions of the panel.
    static func stage(_ state: Model3DChromeState, focused: Bool) -> CGRect {
        let size = state.size
        let top = (state.status == nil ? state.pill.maxY : state.statusRect.maxY) + 8
        let bottom = state.card != nil ? state.cardRect.minY - 8 : size.height - (state.tourCount > 0 ? 46 : 18)
        // Labels need a margin on each side.
        let side: CGFloat = focused ? min(96, size.width * 0.16) : 14
        return CGRect(x: side / size.width, y: top / size.height,
                      width: max(0.2, 1 - side * 2 / size.width), height: max(0.2, (bottom - top) / size.height))
    }

    /// Puts names in a column on each side of the focused parts, in the order of their anchors, never overlapping.
    static func labels(_ items: [(id: String, text: String, anchor: CGPoint)], around object: CGRect,
                       avoiding others: [String: [CGRect]] = [:], in area: CGRect) -> [Model3DLabel] {
        guard !items.isEmpty else { return [] }
        func tagWidth(_ text: String) -> CGFloat { min(area.width * 0.42, width(text, 12, .semibold) + 20) }
        func start(_ text: String, _ anchor: CGPoint, left: Bool) -> CGFloat {
            left ? max(area.minX, min(object.minX - 18 - tagWidth(text), anchor.x - 34 - tagWidth(text)))
                : min(area.maxX - tagWidth(text), max(object.maxX + 18, anchor.x + 34))
        }
        /// What a line to that side costs: its length, and much more where it runs over another label's part.
        func cost(_ item: (id: String, text: String, anchor: CGPoint), left: Bool) -> CGFloat {
            let edge = start(item.text, item.anchor, left: left) + (left ? tagWidth(item.text) : 0)
            let rects = others.filter { $0.key != item.id }.flatMap(\.value)
            let covered = (1...16).filter { step in
                let point = CGPoint(x: item.anchor.x + (edge - item.anchor.x) * CGFloat(step) / 16, y: item.anchor.y - 10 * CGFloat(step) / 16)
                return rects.contains { $0.contains(point) }
            }.count
            return abs(edge - item.anchor.x) * (0.25 + CGFloat(covered) / 16)
        }
        let byX = items.sorted { $0.anchor.x < $1.anchor.x }
        let leftCount = items.count == 1 ? (byX[0].anchor.x < area.midX ? 1 : 0) : (items.count + 1) / 2
        // Sides are shared out by position, unless the other one is clearly freer.
        let sided = byX.enumerated().map { i, item in
            let usual = i < leftCount
            return (item: item, left: cost(item, left: !usual) + 30 < cost(item, left: usual) ? !usual : usual)
        }
        var result: [Model3DLabel] = []
        for left in [true, false] {
            let column = sided.filter { $0.left == left }.map(\.item)
            var rows = column.sorted { $0.anchor.y < $1.anchor.y }.map { item in
                let wide = tagWidth(item.text)
                let x = start(item.text, item.anchor, left: left)
                let y = min(area.maxY - labelHeight, max(area.minY, item.anchor.y - labelHeight / 2 - 10))
                return Model3DLabel(id: item.id, text: item.text, rect: CGRect(x: x, y: y, width: wide, height: labelHeight), anchor: item.anchor)
            }
            for i in rows.indices.dropFirst() { rows[i].rect.origin.y = max(rows[i].rect.minY, rows[i - 1].rect.maxY + 6) }
            var floor = area.maxY
            for i in rows.indices.reversed() {
                rows[i].rect.origin.y = min(rows[i].rect.minY, floor - labelHeight)
                floor = rows[i].rect.minY - 6
            }
            result += rows
        }
        return result
    }
}

@MainActor
final class Model3DChromeModel: ObservableObject {
    @Published var state = Model3DChromeState()
    var onClose: () -> Void = {}
    var onBack: () -> Void = {}
    var onNext: () -> Void = {}
    var onTour: () -> Void = {}
    var onDrag: () -> Void = {}
    var onDrop: () -> Void = {}
}

struct Model3DChromeRoot: View {
    @ObservedObject var model: Model3DChromeModel
    var body: some View { Model3DChrome(state: model.state, model: model) }
}

struct Model3DChrome: View {
    let state: Model3DChromeState
    let model: Model3DChromeModel
    @Environment(\.liveStill) private var still
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            if state.placeholder { placeholder }
            leaders
            ForEach(state.labels) { label in place(label.rect) { tag(label.text) } }
            place(state.pill) { pill }
            if state.closeShown { place(state.closeButton) { close } }
            if let status = state.status { place(state.statusRect) { note(status) } }
            if let card = state.card { place(state.cardRect) { self.card(card) } }
            if state.tourButton != .zero { place(state.tourButton) { tour } }
        }
        .frame(width: state.size.width, height: state.size.height, alignment: .topLeading)
        .environment(\.colorScheme, .light)
    }

    private func place(_ rect: CGRect, @ViewBuilder _ content: () -> some View) -> some View {
        content().frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
    }

    private var pill: some View {
        HStack(spacing: 8) {
            if state.isBuilding { working }
            Text(verbatim: state.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(LiveMetrics.ink)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LiveFrost(radius: LiveMetrics.pill / 2))
        .contentShape(Capsule())
        .gesture(DragGesture(minimumDistance: 1).onChanged { _ in model.onDrag() }.onEnded { _ in model.onDrop() })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.isBuilding ? "\(state.title), building" : state.title)
        .accessibilityHint("Drag to move the model")
    }

    /// A little turning drop of the orb's blue.
    private var working: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still || reduceMotion)) { context in
            let time = still || reduceMotion ? 0.6 : context.date.timeIntervalSinceReferenceDate
            Circle()
                .stroke(AngularGradient(colors: [LiveMetrics.blue.opacity(0), LiveMetrics.blue], center: .center),
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.radians(time * 5))
                .frame(width: 11, height: 11)
        }
    }

    private var placeholder: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still || reduceMotion)) { context in
            let time = still || reduceMotion ? 2 : context.date.timeIntervalSinceReferenceDate
            let shape = LiveBlob(time: time * 2.4, swell: 1)
            shape.fill(RadialGradient(colors: [Color(red: 0.66, green: 0.91, blue: 1), Color(red: 0.12, green: 0.44, blue: 0.98)],
                                      center: UnitPoint(x: 0.34, y: 0.28), startRadius: 0, endRadius: 80))
                .overlay(shape.stroke(.white.opacity(0.8), lineWidth: 1.5))
                .frame(width: 84, height: 84)
                .scaleEffect(reduceMotion ? 1 : 1 + 0.07 * sin(time * 2.6))
                .opacity(0.9)
                .shadow(color: Color(red: 0.1, green: 0.45, blue: 1).opacity(0.45), radius: 18, y: 4)
        }
        .position(x: state.size.width / 2, y: state.size.height / 2)
        .accessibilityLabel("Taking shape")
    }

    private var close: some View {
        Button { model.onClose() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.black.opacity(0.82), in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(LivePress())
        .accessibilityLabel("Close 3D model")
    }

    private func note(_ text: String) -> some View {
        HStack(spacing: 5) {
            if state.isProblem { Image(systemName: "exclamationmark.circle.fill").font(.system(size: 12)).foregroundStyle(.orange) }
            Text(verbatim: text).font(.system(size: 12, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(LiveMetrics.ink.opacity(0.8))
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LiveFrost(radius: 12))
        .help(text)
    }

    /// A white line with a dark edge reads on anything behind it.
    private var leaders: some View {
        Canvas { context, _ in
            for label in state.labels {
                let start = CGPoint(x: label.anchor.x < label.rect.midX ? label.rect.minX + 4 : label.rect.maxX - 4, y: label.rect.midY)
                var line = Path()
                line.move(to: start)
                line.addLine(to: label.anchor)
                context.stroke(line, with: .color(.black.opacity(0.35)), lineWidth: 2.6)
                context.stroke(line, with: .color(.white), lineWidth: 1.2)
                let dot = Path(ellipseIn: CGRect(x: label.anchor.x - 3.5, y: label.anchor.y - 3.5, width: 7, height: 7))
                context.fill(dot, with: .color(.white))
                context.stroke(dot, with: .color(LiveMetrics.blue), lineWidth: 1.8)
            }
        }
        .frame(width: state.size.width, height: state.size.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func tag(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(LiveMetrics.ink)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 8)
            .background(LiveFrost(radius: Model3DLayout.labelHeight / 2))
    }

    private func card(_ card: Model3DCardInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: card.title).font(.system(size: 15, weight: .semibold)).lineLimit(1).frame(height: 19)
            Text(verbatim: card.text)
                .font(.system(size: Model3DLayout.textSize))
                .lineSpacing(1)
                .lineLimit(5)
                .foregroundStyle(LiveMetrics.ink.opacity(0.78))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 5)
            HStack(spacing: 8) {
                Text(verbatim: "\(card.index + 1) of \(card.count)")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(LiveMetrics.ink.opacity(0.5))
                Spacer(minLength: 0)
                arrow("chevron.left", "Previous step", primary: false) { model.onBack() }
                arrow(card.index + 1 == card.count ? "checkmark" : "chevron.right",
                      card.index + 1 == card.count ? "Finish tour" : "Next step", primary: true) { model.onNext() }
            }
            .frame(height: 28)
            .padding(.top, 12)
        }
        .foregroundStyle(LiveMetrics.ink)
        .padding(EdgeInsets(top: 14, leading: 17, bottom: 12, trailing: 17))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .liveCard(radius: 20)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(card.index + 1) of \(card.count): \(card.title). \(card.text)")
    }

    private func arrow(_ symbol: String, _ label: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(primary ? .white : LiveMetrics.ink)
                .frame(width: 40, height: 28)
                .background(primary ? Color.black : Color.black.opacity(0.07), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(LivePress())
        .accessibilityLabel(label)
    }

    private var tour: some View {
        Button { model.onTour() } label: {
            HStack(spacing: 6) {
                Image(systemName: "play.fill").font(.system(size: 9))
                Text(verbatim: "Take the tour · \(state.tourCount) steps").font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.88), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(LivePress())
    }
}
