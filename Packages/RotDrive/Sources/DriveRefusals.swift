import AppKit
import CoreGraphics
import Foundation
import RotCore

/// What a step would do, kept after a refusal so the same thing is not done by another route.
struct RefusedStep {
    private let kind: DriveActionKind
    private let names: Set<String>
    private let text: String
    private let host: String?
    private let app: String?
    private let shortcut: String?
    private let keys: Set<String>
    private let point: NormalizedPoint?
    private let area: NormalizedRect?
    private let verbs: Set<String>

    init(_ proposal: DriveActionProposal, element: AXElementSnapshot?, verbs riskVerbs: (String) -> Set<String>) {
        let action = proposal.action
        kind = action.kind
        var names = [element?.title, element?.label, action.axLabel, proposal.axMenuPath?.last]
        app = action.kind == .openApp ? action.targetAppBundleId?.lowercased() : nil
        // A refused app must also be recognised as its Dock icon or menu entry.
        if let app {
            names.append(app.split(separator: ".").last.map(String.init))
            names.append(NSWorkspace.shared.urlForApplication(withBundleIdentifier: app)?.deletingPathExtension().lastPathComponent)
        }
        self.names = Set(names.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0 != "[secure field]" })
        text = action.text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        host = proposal.targetURL.flatMap(URL.init(string:))?.host?.lowercased()
        shortcut = proposal.shortcutName
        keys = action.kind == .hotkey ? Set((action.keys ?? []).map(ProviderActionDecoder.normalizeKeyName)) : []
        area = element?.rect
        point = (proposal.targetRef == nil ? nil : element?.rect.center) ?? action.point ?? element?.rect.center
        verbs = riskVerbs((self.names.sorted() + [proposal.intent]).joined(separator: " "))
    }

    private var isHarmless: Bool { [.wait, .screenshot, .done, .scroll, .move].contains(kind) }
    private var isPointer: Bool { [.click, .doubleClick, .rightClick, .drag, .axPress, .browserClick].contains(kind) }

    func repeats(_ refused: RefusedStep) -> Bool {
        if isHarmless { return false }
        if !names.isDisjoint(with: refused.names) || !verbs.isDisjoint(with: refused.verbs) { return true }
        if !text.isEmpty, text == refused.text { return true }
        if let other = refused.host, host == other || text.contains(other) { return true }
        if let app, app == refused.app { return true }
        if let shortcut, shortcut == refused.shortcut { return true }
        if !keys.isEmpty, keys == refused.keys { return true }
        if isPointer, refused.isPointer, let point {
            if let area = refused.area, DriveCoordinateMath.contains(point: point, in: [area]) { return true }
            if let other = refused.point, hypot(point.x - other.x, point.y - other.y) < 0.02 { return true }
        }
        return false
    }

    /// Steps whose effect cannot be read off a named control.
    var couldCommit: Bool {
        switch kind {
        case .typeText, .axSetValue, .browserFill, .browserNavigate, .runShortcut, .drag: true
        case .hotkey: !keys.isDisjoint(with: ["return", "enter", "space", "cmd", "ctrl"])
        case .click, .doubleClick, .rightClick, .axPress, .browserClick: names.isEmpty
        case .openApp, .move, .scroll, .wait, .screenshot, .done: false
        }
    }
}
