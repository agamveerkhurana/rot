import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import RotCore

/// The original editable control is the only possible insertion target.
/// Never infer a target from a bundle name alone, or post a key to whatever is in front.
@MainActor
public struct DictationTarget {
    public let bundleID: String
    public let pid: pid_t
    private let window: CFTypeRef
    private let field: CFTypeRef
    private let write: (String) -> Bool

    init(bundleID: String, pid: pid_t, window: CFTypeRef, field: CFTypeRef, write: @escaping (String) -> Bool) {
        self.bundleID = bundleID
        self.pid = pid
        self.window = window
        self.field = field
        self.write = write
    }

    public func insert(_ text: String, matching current: DictationTarget?) -> Bool {
        guard !text.isEmpty, let current, !Task.isCancelled, bundleID == current.bundleID,
              pid == current.pid, CFEqual(window, current.window), CFEqual(field, current.field) else { return false }
        return write(text)
    }

    /// Only role, editability and identity are queried. Surrounding text is never read.
    public static func focused() -> DictationTarget? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
              !ScreenSource.blockedBundles.union(ScreenSource.lookOnlyBundles).contains(bundle.lowercased()), app.processIdentifier != getpid()
        else { return nil }
        let pid = app.processIdentifier
        let ax = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(ax, 0.08) == .success,
              let window = element(ax, kAXFocusedWindowAttribute, pid: pid),
              let field = element(ax, kAXFocusedUIElementAttribute, pid: pid),
              let owner = element(field, kAXWindowAttribute, pid: pid), CFEqual(owner, window)
        else { return nil }
        var role: CFTypeRef?, subrole: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &role) == .success,
              let role = role as? String, ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) else { return nil }
        let status = AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole)
        guard status == .attributeUnsupported || status == .noValue ||
              (status == .success && (subrole as? String)?.lowercased().contains("secure") == false)
        else { return nil }
        var writable = DarwinBoolean(false)
        let canInsert = AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable) == .success && writable.boolValue
        return DictationTarget(bundleID: bundle, pid: pid, window: window, field: field) { text in
            guard !IsSecureEventInputEnabled(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            if canInsert { return AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) == .success }
            return type(text, into: pid)
        }
    }

    /// Browsers and many other apps don't let another app insert text, so it is typed. The keys go to that one app and the
    /// clipboard is left alone. A line break could send a message, so it becomes a space.
    private static func type(_ text: String, into pid: pid_t) -> Bool {
        let source = CGEventSource(stateID: .privateState)
        var pending = Array(text.split(whereSeparator: \.isNewline).joined(separator: " "))[...]
        while !pending.isEmpty {
            // macOS drops what does not fit in one event, about 20 units. Whole characters stay together.
            var units: [UniChar] = []
            while let next = pending.first, units.isEmpty || units.count + next.utf16.count <= 20 {
                units += Array(next.utf16)
                pending.removeFirst()
            }
            for isDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown) else { return false }
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event.postToPid(pid)
            }
        }
        return true
    }

    private static func element(_ parent: AXUIElement, _ key: String, pid: pid_t) -> AXUIElement? {
        var value: CFTypeRef?, actual: pid_t = 0
        guard AXUIElementCopyAttributeValue(parent, key as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        guard AXUIElementGetPid(element, &actual) == .success, actual == pid,
              AXUIElementSetMessagingTimeout(element, 0.08) == .success else { return nil }
        return element
    }
}
