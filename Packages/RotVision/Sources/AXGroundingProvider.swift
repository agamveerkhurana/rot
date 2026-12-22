import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RotCore

/// Snapshot of one accessible UI element without ever copying editable/secure `kAXValueAttribute`.
public struct AXElementSnapshot: Sendable, Equatable, Identifiable {
    public let id: String
    public let role: String
    public let label: String
    public let help: String?
    public let identifier: String?
    public let frameCG: CGRect
    public let rectNorm: NormalizedRect
    public let isEnabled: Bool
    public let isSecureField: Bool

    public init(
        id: String = UUID().uuidString.lowercased(),
        role: String,
        label: String,
        help: String? = nil,
        identifier: String? = nil,
        frameCG: CGRect,
        rectNorm: NormalizedRect,
        isEnabled: Bool = true,
        isSecureField: Bool = false
    ) {
        self.id = id
        self.role = role
        self.label = label
        self.help = help
        self.identifier = identifier
        self.frameCG = frameCG
        self.rectNorm = rectNorm
        self.isEnabled = isEnabled
        self.isSecureField = isSecureField
    }
}

public struct AXTreeSnapshot: Sendable, Equatable {
    public let windowId: CGWindowID?
    public let ownerPid: pid_t
    public let windowTitleHash: Int?
    public let elements: [AXElementSnapshot]
    public let secureFieldRectsCG: [CGRect]
    public let capturedAt: Date
    public let truncated: Bool

    public init(
        windowId: CGWindowID?,
        ownerPid: pid_t,
        windowTitleHash: Int?,
        elements: [AXElementSnapshot],
        secureFieldRectsCG: [CGRect],
        capturedAt: Date = Date(),
        truncated: Bool = false
    ) {
        self.windowId = windowId
        self.ownerPid = ownerPid
        self.windowTitleHash = windowTitleHash
        self.elements = elements
        self.secureFieldRectsCG = secureFieldRectsCG
        self.capturedAt = capturedAt
        self.truncated = truncated
    }
}

public enum SpatialDirection: String, Sendable, Equatable {
    case leftmost
    case rightmost
    case topmost
    case bottommost
}

/// Pure, safe deterministic & fuzzy label matcher replacing v1's brittle `grounding.py`.
/// - Never splits real button labels like `"Save and Close"` on `" and "`.
/// - Uses tight IoU / relative-center deduplication instead of hardcoded `0.008`.
/// - Contains ZERO hardcoded Chess AX hacks (accessible descriptions match naturally as Tier 0 candidates).
public enum AXLabelMatcher {
    private static let uiSuffixes: Set<String> = [
        "button", "buttons", "icon", "icons", "menu", "menus", "tab", "tabs",
        "link", "links", "checkbox", "checkboxes", "field", "fields",
        "toggle", "switch", "dropdown", "slider", "cell", "row",
        "control", "option", "item", "badge"
    ]

    /// The words that tell a control apart, without what kind of thing it is or where it sits.
    public static func nameWords(_ label: String) -> Set<String> {
        let all = Set(normalize(label).split(separator: " ").map(String.init))
        let telling = all.subtracting(uiSuffixes).subtracting(["the", "a", "an", "in", "on", "app", "dock", "bar"])
        return telling.isEmpty ? all : telling
    }

    public static func normalize(_ text: String) -> String {
        let folded = text
            .precomposedStringWithCompatibilityMapping
            .lowercased()
            .replacingOccurrences(of: "’s", with: "")
            .replacingOccurrences(of: "'s", with: "")
        var tokens: [String] = []
        var current = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens.joined(separator: " ")
    }

    public static func parseTargetQuery(_ rawQuery: String) -> (phrase: String, direction: SpatialDirection?) {
        var text = normalize(rawQuery)
        let leadingPrefixes = [
            "point to the ", "point to ", "point at the ", "point at ", "point out the ", "point out ",
            "where is the ", "where is my ", "where is ", "where are the ", "where are ",
            "circle the ", "circle ", "highlight the ", "highlight ", "find the ", "find ",
            "show me the ", "show me ", "click the ", "click ", "tap the ", "tap ",
            "locate the ", "locate ", "the "
        ]
        for prefix in leadingPrefixes {
            if text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
                break
            }
        }
        var direction: SpatialDirection?
        for candidate in [SpatialDirection.leftmost, .rightmost, .topmost, .bottommost] {
            let token = candidate.rawValue + " "
            if text.hasPrefix(token) {
                direction = candidate
                text = String(text.dropFirst(token.count))
                break
            }
        }
        let words = text.split(separator: " ").map(String.init)
        if words.count > 1, let last = words.last, uiSuffixes.contains(last) {
            text = words.dropLast().joined(separator: " ")
        }
        return (text, direction)
    }

    /// Scores candidates against `query`, returning deduplicated `GroundCandidate`s ranked best-first.
    public static func match(
        query: String,
        elements: [AXElementSnapshot],
        displayPixels: PixelSize? = nil,
        maxResults: Int = 8
    ) -> [GroundCandidate] {
        let parsed = parseTargetQuery(query)
        let targetNorm = parsed.phrase
        guard !targetNorm.isEmpty else { return [] }
        let targetTokens = Set(targetNorm.split(separator: " ").map(String.init))

        var scored: [(candidate: GroundCandidate, score: Double)] = []
        for elem in elements {
            // Skip secure fields from ever being surfaced as matched labels.
            guard !elem.isSecureField else { continue }
            // Skip full-window wrappers only (never drop large cards/boards/sidebars).
            if elem.rectNorm.width > 0.92 && elem.rectNorm.height > 0.92 { continue }
            let labelNorm = normalize(elem.label)
            guard !labelNorm.isEmpty else { continue }

            let score = matchScore(target: targetNorm, targetTokens: targetTokens, label: labelNorm)
            guard score >= 0.55 else { continue }
            let candidate = GroundCandidate(
                id: elem.id,
                label: elem.label,
                point: elem.rectNorm.center,
                rect: elem.rectNorm,
                confidence: min(0.98, score),
                source: "accessibility"
            )
            scored.append((candidate, score))
        }

        let deduped = deduplicate(scored, displayPixels: displayPixels)
        guard !deduped.isEmpty else { return [] }

        if let direction = parsed.direction {
            let sortedByAxis = deduped.sorted { a, b in
                let ca = a.candidate.point
                let cb = b.candidate.point
                switch direction {
                case .leftmost: return ca.x < cb.x
                case .rightmost: return ca.x > cb.x
                case .topmost: return ca.y < cb.y
                case .bottommost: return ca.y > cb.y
                }
            }
            if sortedByAxis.count >= 2 {
                let first = sortedByAxis[0].candidate
                let second = sortedByAxis[1].candidate
                let sep = (direction == .leftmost || direction == .rightmost)
                    ? abs(first.point.x - second.point.x)
                    : abs(first.point.y - second.point.y)
                if sep > 0.002 {
                    let chosen = GroundCandidate(
                        id: first.id,
                        label: first.label,
                        point: first.point,
                        rect: first.rect,
                        confidence: min(0.98, max(first.confidence, 0.92)),
                        source: first.source
                    )
                    return [chosen]
                }
            } else {
                return [sortedByAxis[0].candidate]
            }
        }

        return deduped
            .sorted {
                if abs($0.score - $1.score) > 1e-6 { return $0.score > $1.score }
                return $0.candidate.label.count < $1.candidate.label.count
            }
            .prefix(maxResults)
            .map(\.candidate)
    }

    private static func matchScore(target: String, targetTokens: Set<String>, label: String) -> Double {
        if label == target { return 0.98 }
        // Support literal substring like "white king e1" matching "white king" with exact word boundary.
        let labelTokensList = label.split(separator: " ").map(String.init)
        let labelTokens = Set(labelTokensList)
        if label.hasPrefix(target + " ") || label.hasSuffix(" " + target) || label.contains(" " + target + " ") {
            return 0.91
        }
        guard !targetTokens.isEmpty, !labelTokens.isEmpty else { return 0.0 }
        let intersection = targetTokens.intersection(labelTokens)
        guard !intersection.isEmpty else { return 0.0 }
        let union = targetTokens.union(labelTokens)
        let jaccard = Double(intersection.count) / Double(union.count)
        let coverage = Double(intersection.count) / Double(targetTokens.count)
        if coverage == 1.0 && jaccard >= 0.5 { return 0.85 + 0.05 * jaccard }
        return 0.45 * jaccard + 0.35 * coverage
    }

    private static func deduplicate(
        _ items: [(candidate: GroundCandidate, score: Double)],
        displayPixels: PixelSize?
    ) -> [(candidate: GroundCandidate, score: Double)] {
        let sorted = items.sorted { $0.score > $1.score }
        var kept: [(candidate: GroundCandidate, score: Double)] = []
        let dispW = Double(displayPixels?.width ?? 1512)
        let dispH = Double(displayPixels?.height ?? 982)
        for entry in sorted {
            let duplicate = kept.contains { existing in
                if normalize(existing.candidate.label) != normalize(entry.candidate.label) {
                    return false
                }
                guard let r1 = existing.candidate.rect, let r2 = entry.candidate.rect else {
                    let dx = (existing.candidate.point.x - entry.candidate.point.x) * dispW
                    let dy = (existing.candidate.point.y - entry.candidate.point.y) * dispH
                    return hypot(dx, dy) < 8.0
                }
                if SpatialDeduplicator.iou(r1, r2) > 0.65 { return true }
                let dx = (r1.center.x - r2.center.x) * dispW
                let dy = (r1.center.y - r2.center.y) * dispH
                let minDimPx = min(min(r1.width * dispW, r1.height * dispH), min(r2.width * dispW, r2.height * dispH))
                return hypot(dx, dy) < min(8.0, 0.4 * minDimPx)
            }
            if !duplicate { kept.append(entry) }
        }
        return kept
    }
}

/// Tier 0 Accessibility provider: viewport-clipped, zero hit-test storm. An unfinished read blocks the screenshot,
/// because a password field could have been missed, so the limits must fit large windows. Each element costs one message.
public struct AXGroundingProvider: Sendable {
    public static let indexedRoles: Set<String> = [
        "AXButton", "AXMenuButton", "AXPopUpButton", "AXRadioButton", "AXCheckBox",
        "AXLink", "AXTab", "AXImage", "AXTextField", "AXTextArea", "AXStaticText",
        "AXComboBox", "AXSlider", "AXMenuItem", "AXRow", "AXCell", "AXOutlineRow",
        "AXDisclosureTriangle", "AXValueIndicator", "AXGroup"
    ]

    private let maxNodes: Int
    private let wallClockBudgetSeconds: TimeInterval
    private let ipcTimeoutSeconds: Float

    public init(
        maxNodes: Int = 20_000,
        wallClockBudgetSeconds: TimeInterval = 2,
        ipcTimeoutSeconds: Float = 0.25
    ) {
        self.maxNodes = maxNodes
        self.wallClockBudgetSeconds = wallClockBudgetSeconds
        self.ipcTimeoutSeconds = ipcTimeoutSeconds
    }

    /// One window as Accessibility describes it.
    public struct WindowRead: Sendable {
        public let window: WindowMetadata
        public let tree: AXTreeSnapshot
        /// The page a browser window shows. Nil when it could not be read.
        public let address: String?
        public let isFocused: Bool
        /// False for a list or bubble a window opened, such as a browser's address suggestions.
        public var isStandard = true
        public var isFullScreen = false

        /// The window this one popped up from, if it is a list or bubble inside it.
        func host(in reads: [WindowRead]) -> WindowRead? {
            guard !isStandard else { return nil }
            return reads.first {
                $0.isStandard && $0.window.ownerPid == window.ownerPid && $0.window.frameCG.insetBy(dx: -2, dy: -2).contains(window.frameCG)
            }
        }
    }

    /// Reads the given on-screen windows of one app. A window Accessibility does not list is left out:
    /// it is usually a piece of another one, such as the separate toolbar of a full-screen browser.
    public func read(_ windows: [WindowMetadata], displayFrameCG: CGRect) -> [WindowRead] {
        guard AXIsProcessTrusted(), let pid = windows.first?.ownerPid, pid != getpid() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        let focused = readElement(app, kAXFocusedWindowAttribute)
        var listed = (readValue(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        if let focused, !listed.contains(where: { CFEqual($0, focused) }) { listed.insert(focused, at: 0) }
        var free = windows
        // The focused window chooses first, so another window of the same size can't take its place.
        listed = listed.filter { item in focused.map { CFEqual(item, $0) } ?? false }
            + listed.filter { item in !(focused.map { CFEqual(item, $0) } ?? false) }
        let deadline = ProcessInfo.processInfo.systemUptime + wallClockBudgetSeconds
        return listed.compactMap { element in
            guard let frame = readFrameCG(element) else { return nil }
            let title = readString(element, kAXTitleAttribute)
            let same = free.filter { Self.sameFrame($0.frameCG, frame) }
            // A title can change between the two lists, so it only decides between windows in the same place.
            guard let window = same.count < 2 ? same.first
                : same.first(where: { ScreenSource.titlesMatch(title, $0.title, bundleID: $0.bundleId ?? "") }) else { return nil }
            free.removeAll { $0.windowId == window.windowId }
            return WindowRead(
                window: window, tree: walk(element, of: window, displayFrameCG: displayFrameCG, deadline: deadline),
                address: [readString(element, kAXDocumentAttribute), readString(element, kAXURLAttribute)]
                    .compactMap { $0 }.first { !$0.isEmpty },
                isFocused: focused.map { CFEqual(element, $0) } ?? false,
                isStandard: [kAXStandardWindowSubrole, kAXDialogSubrole].contains(readString(element, kAXSubroleAttribute) ?? kAXStandardWindowSubrole),
                isFullScreen: (readValue(element, "AXFullScreen") as? NSNumber)?.boolValue ?? false
            )
        }
    }

    /// Apps built on Electron describe their controls only after a helper asks them to, and need a moment to do it.
    /// Other apps don't know this attribute and are left alone.
    public static func askForControls(pid: pid_t) {
        guard AXIsProcessTrusted(), pid != getpid() else { return }
        let app = AXUIElementCreateApplication(pid), key = "AXManualAccessibility" as CFString
        var current: CFTypeRef?
        guard AXUIElementSetMessagingTimeout(app, 0.25) == .success,
              AXUIElementCopyAttributeValue(app, key, &current) == .success, (current as? NSNumber)?.boolValue != true else { return }
        AXUIElementSetAttributeValue(app, key, kCFBooleanTrue)
    }

    /// The names and places of Dock icons and menu bar items. These belong to no window.
    public static func systemItems(frontPid: pid_t?, displayFrameCG: CGRect) -> [AXElementSnapshot] {
        let reader = AXGroundingProvider(wallClockBudgetSeconds: 0.4, ipcTimeoutSeconds: 0.1)
        return reader.readSystemItems(frontPid: frontPid, displayFrameCG: displayFrameCG)
    }

    private func readSystemItems(frontPid: pid_t?, displayFrameCG: CGRect) -> [AXElementSnapshot] {
        guard AXIsProcessTrusted() else { return [] }
        func running(_ bundle: String) -> pid_t? {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.processIdentifier
        }
        var roots: [(element: AXUIElement, kind: String)] = []
        if let pid = running("com.apple.dock"), let list = (readValue(AXUIElementCreateApplication(pid), kAXChildrenAttribute) as? [AXUIElement])?.first {
            roots.append((list, "Dock"))
        }
        if let frontPid, let bar = readElement(AXUIElementCreateApplication(frontPid), kAXMenuBarAttribute) { roots.append((bar, "menu bar")) }
        for pid in ["com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver"].compactMap(running) {
            if let bar = readElement(AXUIElementCreateApplication(pid), "AXExtrasMenuBar") { roots.append((bar, "menu bar")) }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + wallClockBudgetSeconds
        return roots.flatMap { root -> [AXElementSnapshot] in
            var found: [AXElementSnapshot] = []
            // The menus themselves are children of the bar's items. They are closed, so one level is enough there.
            var level = (readValue(root.element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            for depth in 0..<4 {
                var next: [AXUIElement] = []
                for item in level where ProcessInfo.processInfo.systemUptime < deadline {
                    guard let values = readAll(item), let box = Self.frame(values), !box.isEmpty,
                          let place = CoordinateMapper.cgRectToNormalizedClipped(box, in: displayFrameCG),
                          displayFrameCG.contains(CGPoint(x: box.midX, y: box.midY)) else { continue }
                    let role = values[kAXRoleAttribute] as? String ?? ""
                    let name = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { values[$0] as? String }.first { !$0.isEmpty }
                    if let name {
                        found.append(AXElementSnapshot(role: role, label: "\(name) (\(root.kind))", frameCG: box, rectNorm: place))
                    } else if depth < 3, role != "AXMenu" {
                        next += (values[kAXChildrenAttribute] as? [AXUIElement]) ?? []
                    }
                }
                level = next
            }
            return found
        }
    }

    private func walk(_ targetWindow: AXUIElement, of window: WindowMetadata, displayFrameCG: CGRect, deadline: TimeInterval) -> AXTreeSnapshot {
        // Each element travels with the area it can be seen through. Whatever is scrolled out of it is not in the picture.
        let windowArea = window.frameCG.intersection(displayFrameCG)
        var queue: [(element: AXUIElement, clip: CGRect)] = [(targetWindow, windowArea)]
        var visited: Set<AXElementKey> = [AXElementKey(targetWindow)]

        var elements: [AXElementSnapshot] = []
        var secureRects: [CGRect] = []
        var index = 0
        var truncated = false

        while index < queue.count {
            if index >= maxNodes || ProcessInfo.processInfo.systemUptime >= deadline {
                truncated = true
                break
            }
            let (item, clip) = queue[index]
            index += 1

            // An element that closed during the read is not on screen. One that did not answer might be a password field.
            // A busy app can miss one reply, so ask once more before giving up on the picture.
            guard let values = readAll(item) ?? readAll(item) else { truncated = true; continue }
            if values.isEmpty { continue }
            let role = values[kAXRoleAttribute] as? String ?? ""
            let box = Self.frame(values)

            // Prune invisible or completely off-display subtrees early.
            if let box, !box.isEmpty, !box.intersects(clip) {
                continue
            }
            let inner = role == "AXScrollArea" ? box.map { $0.isEmpty ? clip : clip.intersection($0) } ?? clip : clip

            let isSecure = role.lowercased().contains("secure") ||
                ((values[kAXSubroleAttribute] as? String)?.lowercased().contains("secure") == true)
            if isSecure {
                if let box, !box.isEmpty { secureRects.append(box) }
                else { truncated = true }
                continue
            }

            if Self.indexedRoles.contains(role), let box, !box.isEmpty,
               let rectNorm = CoordinateMapper.cgRectToNormalizedClipped(box, in: displayFrameCG) {
                // Privacy: NEVER read kAXValueAttribute of text/secure inputs.
                let title = values[kAXTitleAttribute] as? String ?? ""
                let desc = values[kAXDescriptionAttribute] as? String ?? ""
                let placeholder = (role == "AXTextField" || role == "AXTextArea") ? (values[kAXPlaceholderValueAttribute] as? String ?? "") : ""
                let label = !title.isEmpty ? title : (!desc.isEmpty ? desc : placeholder)
                let help = values[kAXHelpAttribute] as? String
                let identifier = values[kAXIdentifierAttribute] as? String

                let keepGroup = role != "AXGroup" || !label.isEmpty
                if keepGroup && !label.isEmpty && label.unicodeScalars.count <= 180 {
                    let enabled = (values[kAXEnabledAttribute] as? NSNumber)?.boolValue ?? true
                    elements.append(AXElementSnapshot(
                        role: role,
                        label: label,
                        help: help,
                        identifier: identifier,
                        frameCG: box,
                        rectNorm: rectNorm,
                        isEnabled: enabled,
                        isSecureField: isSecure
                    ))
                }
            }

            if queue.count < maxNodes,
               let children = values[kAXChildrenAttribute] as? [AXUIElement] {
                for child in children {
                    guard queue.count < maxNodes else {
                        truncated = true
                        break
                    }
                    let key = AXElementKey(child)
                    if visited.insert(key).inserted {
                        queue.append((child, inner))
                    }
                }
            }
        }

        return AXTreeSnapshot(
            windowId: window.windowId,
            ownerPid: window.ownerPid,
            windowTitleHash: window.titleHash,
            elements: elements,
            secureFieldRectsCG: secureRects,
            capturedAt: Date(),
            truncated: truncated
        )
    }

    private func readValue(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementSetMessagingTimeout(element, ipcTimeoutSeconds) == .success,
              AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private func readElement(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        guard let ref = readValue(element, key), CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private func readString(_ element: AXUIElement, _ key: String) -> String? {
        readValue(element, key) as? String
    }

    /// Everything the walk needs, never the value of a text field.
    private static let walkAttributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute,
        kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute, kAXIdentifierAttribute,
        kAXEnabledAttribute, kAXChildrenAttribute
    ]

    /// All attributes in one message. Nil when the app did not answer, empty when the element no longer exists.
    private func readAll(_ element: AXUIElement) -> [String: CFTypeRef]? {
        AXUIElementSetMessagingTimeout(element, ipcTimeoutSeconds)
        for _ in 0..<2 {
            var result: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(
                element, Self.walkAttributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &result)
            if status == .invalidUIElement { return [:] }
            guard status == .success, let list = result as [AnyObject]?, list.count == Self.walkAttributes.count else { continue }
            var values: [String: CFTypeRef] = [:]
            var unanswered = false
            for (name, value) in zip(Self.walkAttributes, list) {
                if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
                    var code = AXError.success
                    AXValueGetValue(value as! AXValue, .axError, &code)
                    if code == .invalidUIElement { return [:] }
                    if code == .cannotComplete { unanswered = true }
                    continue
                }
                values[name] = value
            }
            if !unanswered { return values.isEmpty ? nil : values }
        }
        return nil
    }

    static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.maxX - b.maxX) <= 2 && abs(a.maxY - b.maxY) <= 2
    }

    private func readFrameCG(_ element: AXUIElement) -> CGRect? {
        var values: [String: CFTypeRef] = [:]
        values[kAXPositionAttribute] = readValue(element, kAXPositionAttribute)
        values[kAXSizeAttribute] = readValue(element, kAXSizeAttribute)
        return Self.frame(values)
    }

    private static func frame(_ values: [String: CFTypeRef]) -> CGRect? {
        guard let posRef = values[kAXPositionAttribute], CFGetTypeID(posRef) == AXValueGetTypeID(),
              let sizeRef = values[kAXSizeAttribute], CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var p = CGPoint.zero
        var s = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &p),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }
}

/// Hashable cycle-safe wrapper around `AXUIElement` using `CFHash` + `CFEqual`.
private struct AXElementKey: Hashable {
    let element: AXUIElement

    init(_ element: AXUIElement) { self.element = element }

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }

    static func == (lhs: AXElementKey, rhs: AXElementKey) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}
