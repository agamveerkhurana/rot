import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os
import RotCore

public struct FrontmostWindowInfo: Equatable, Sendable {
    public let pid: pid_t
    public let bundleId: String?
    public let appName: String?
    public let windowTitle: String?
    public let urlOrigin: String?
    public let isSecureInput: Bool

    public init(
        pid: pid_t,
        bundleId: String?,
        appName: String?,
        windowTitle: String?,
        urlOrigin: String? = nil,
        isSecureInput: Bool = false
    ) {
        self.pid = pid
        self.bundleId = bundleId
        self.appName = appName
        self.windowTitle = windowTitle
        self.urlOrigin = urlOrigin
        self.isSecureInput = isSecureInput
    }
}

public protocol AppActionProviding: Sendable {
    func openApp(bundleId: String) async throws
    func openURL(_ url: URL) async throws
    func runShortcut(name: String, allowlist: Set<String>) async throws -> String
}

private let lowercasedOwnBundleIDs = Set(RiskPolicy.defaultOwnBundleIDs.map { $0.lowercased() })
private let lowercasedBlockedBundleIDs = Set(RiskPolicy.defaultBlockedBundleIDs.map { $0.lowercased() })

/// Layer 0: Native app activation, allowlisted URL opening, and non-shell `shortcuts run`.
public struct SystemAppActionLayer: AppActionProviding {
    private static let allowedURLSchemes: Set<String> = ["http", "https", "mailto"]
    private static let blockedShortcutPrefixes = ["-"]

    public init() {}

    public func openApp(bundleId: String) async throws {
        let lower = bundleId.lowercased()
        if lowercasedOwnBundleIDs.contains(lower) || lowercasedBlockedBundleIDs.contains(lower) {
            throw AppError(
                code: .driveBlocked,
                userMessage: "Refusing to open protected application \(bundleId)."
            )
        }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else {
            throw AppError(
                code: .invalidInput,
                userMessage: "Application '\(bundleId)' is not installed."
            )
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
    }

    public func openURL(_ url: URL) async throws {
        guard let scheme = url.scheme?.lowercased(), Self.allowedURLSchemes.contains(scheme) else {
            throw AppError(
                code: .securityViolation,
                userMessage: "Refusing to open URL with unsupported scheme."
            )
        }
        let opened = NSWorkspace.shared.open(url)
        if !opened {
            throw AppError(code: .internalError, userMessage: "macOS declined to open the URL.")
        }
    }

    public func runShortcut(name: String, allowlist: Set<String>) async throws -> String {
        guard allowlist.contains(name) else {
            throw AppError(
                code: .driveBlocked,
                userMessage: "Shortcut '\(name)' is not in your allowlist."
            )
        }
        guard !name.isEmpty, name.count <= 128,
              !Self.blockedShortcutPrefixes.contains(where: { name.hasPrefix($0) }),
              !name.contains("\0") else {
            throw AppError(code: .invalidInput, userMessage: "Invalid shortcut name.")
        }

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            process.arguments = ["run", name]
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if !Task.isCancelled && process.isRunning {
                    process.terminate()
                }
            }

            process.terminationHandler = { proc in
                timeoutTask.cancel()
                let stdoutData = outPipe.fileHandleForReading.readData(ofLength: 32_768)
                let stderrData = errPipe.fileHandleForReading.readData(ofLength: 8_192)
                if proc.terminationStatus == 0 {
                    let text = String(decoding: stdoutData, as: UTF8.self)
                    continuation.resume(returning: text)
                } else {
                    let err = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(throwing: AppError(
                        code: .internalError,
                        userMessage: "Shortcut '\(name)' failed to run.",
                        technicalDetail: err.isEmpty ? "exit \(proc.terminationStatus)" : err
                    ))
                }
            }

            do {
                try process.run()
            } catch {
                timeoutTask.cancel()
                continuation.resume(throwing: AppError(
                    code: .internalError,
                    userMessage: "Failed to launch shortcuts CLI.",
                    technicalDetail: error.localizedDescription
                ))
            }
        }
    }
}

/// Whether the user's own words name an app or a site, so opening it needs no second approval.
enum DriveNames {
    static func goal(_ goal: String, namesApp bundleId: String) -> Bool {
        var names = [bundleId.split(separator: ".").last.map(String.init) ?? bundleId]
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            names.append(url.deletingPathExtension().lastPathComponent)
        }
        return names.contains { mentions(goal, $0) }
    }

    static func goal(_ goal: String, namesSite address: String?) -> Bool {
        guard let host = address.flatMap(URL.init(string:))?.host?.lowercased() else { return false }
        let site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        // Only the exact host, or "youtube" for youtube.com. A lookalike such as youtube.example.com does not count.
        let parts = site.split(separator: ".")
        return mentions(goal, site) || parts.count == 2 && mentions(goal, String(parts[0]))
    }

    static func browser(for address: String?) -> String? {
        address.flatMap(URL.init(string:)).flatMap(NSWorkspace.shared.urlForApplication(toOpen:))
            .flatMap(Bundle.init(url:))?.bundleIdentifier?.lowercased()
    }

    private static func mentions(_ goal: String, _ name: String) -> Bool {
        name.count > 1 && goal.range(of: "(?<![\\p{L}\\p{N}.-])\(NSRegularExpression.escapedPattern(for: name))(?![\\p{L}\\p{N}-]|\\.[\\p{L}\\p{N}])",
                                     options: [.regularExpression, .caseInsensitive]) != nil
    }
}

public protocol AXActionProviding: Sendable {
    func frontmostWindow() async -> FrontmostWindowInfo?
    func snapshotElements(
        displayId: CGDirectDisplayID,
        displayBoundsCG: CGRect,
        maxNodes: Int
    ) async -> [AXElementSnapshot]
    func pressElement(ref: String?, label: String?, role: String?, pid: pid_t?) async -> Result<Void, AppError>
    func setElementValue(_ text: String, ref: String?, label: String?, role: String?, pid: pid_t?) async -> Result<Void, AppError>
    func pressMenuPath(_ path: [String], pid: pid_t?) async -> Result<Void, AppError>
    func enableManualAccessibility(pid: pid_t, bundleId: String?) async
    /// Where to click right now: the named control's present centre, or the point itself.
    /// Refuses a password field and anything that is not part of the app in front.
    func clickPoint(_ point: CGPoint, ref: String?) async -> Result<CGPoint, AppError>
    func snapshotElements(
        displayId: CGDirectDisplayID,
        displayBoundsCG: CGRect,
        maxNodes: Int,
        budget: TimeInterval
    ) async -> [AXElementSnapshot]
    /// A cheap fingerprint of the front window's contents, for noticing when an app has stopped changing.
    func windowDigest() async -> UInt64
    /// What is really at a point, for one the list of controls does not cover.
    func element(at point: CGPoint, displayId: CGDirectDisplayID, displayBoundsCG: CGRect) async -> AXElementSnapshot?
}

public extension AXActionProviding {
    func snapshotElements(displayId: CGDirectDisplayID, displayBoundsCG: CGRect, maxNodes: Int, budget: TimeInterval) async -> [AXElementSnapshot] {
        await snapshotElements(displayId: displayId, displayBoundsCG: displayBoundsCG, maxNodes: maxNodes)
    }
    func windowDigest() async -> UInt64 { 0 }
    func element(at point: CGPoint, displayId: CGDirectDisplayID, displayBoundsCG: CGRect) async -> AXElementSnapshot? { nil }
}

/// Layer 1: Semantic `AXUIElement` automation (AX-first, pixel-last) with Electron `AXManualAccessibility`
/// support and hard refusal on `AXSecureTextField` / blocked apps.
public final class SystemAXActionLayer: AXActionProviding, @unchecked Sendable {
    private static let chromiumBundlePrefixes = [
        "com.google.chrome", "com.microsoft.vscode", "com.tinyspeck.slackmacgap",
        "com.hnc.discord", "notion.id", "company.thebrowser.browser", "com.brave.browser",
        "com.electron."
    ]
    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXMenuButton", "AXPopUpButton", "AXRadioButton", "AXCheckBox",
        "AXLink", "AXTab", "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
        "AXMenuItem", "AXDisclosureTriangle", "AXSlider", "AXIncrementor", "AXSecureTextField"
    ]

    /// The very controls the model was shown, so a ref never means a lookalike found later.
    private struct Known {
        let element: AXUIElement
        let pid: pid_t
        let role: String
        let label: String
    }
    private let known = OSAllocatedUnfairLock<[String: Known]>(uncheckedState: [:])

    public init() {}

    public func frontmostWindow() async -> FrontmostWindowInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        let bundleId = app.bundleIdentifier
        let secure = IsSecureEventInputEnabled()
        var title: String?
        if AXIsProcessTrusted(), !lowercasedBlockedBundleIDs.contains(bundleId?.lowercased() ?? "") {
            title = Self.readFocusedWindowTitle(pid: pid)
        }
        return FrontmostWindowInfo(
            pid: pid,
            bundleId: bundleId,
            appName: app.localizedName,
            windowTitle: title,
            isSecureInput: secure
        )
    }

    public func enableManualAccessibility(pid: pid_t, bundleId: String?) async {
        guard AXIsProcessTrusted(), pid != getpid() else { return }
        if let bundle = bundleId?.lowercased() {
            if lowercasedBlockedBundleIDs.contains(bundle) || lowercasedOwnBundleIDs.contains(bundle) {
                return
            }
            guard Self.chromiumBundlePrefixes.contains(where: { bundle.hasPrefix($0) }) else {
                return
            }
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    public func snapshotElements(
        displayId: CGDirectDisplayID,
        displayBoundsCG: CGRect,
        maxNodes: Int = 250
    ) async -> [AXElementSnapshot] {
        await snapshotElements(displayId: displayId, displayBoundsCG: displayBoundsCG, maxNodes: maxNodes, budget: 0.6)
    }

    public func snapshotElements(
        displayId: CGDirectDisplayID,
        displayBoundsCG: CGRect,
        maxNodes: Int,
        budget: TimeInterval
    ) async -> [AXElementSnapshot] {
        known.withLockUnchecked { $0 = [:] }
        guard AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid() else {
            return []
        }
        let bundleLower = front.bundleIdentifier?.lowercased() ?? ""
        if lowercasedBlockedBundleIDs.contains(bundleLower) || lowercasedOwnBundleIDs.contains(bundleLower) {
            return []
        }
        let (list, elements) = Self.walkTree(
            pid: front.processIdentifier,
            displayId: displayId,
            displayBoundsCG: displayBoundsCG,
            maxNodes: min(250, max(1, maxNodes)),
            budget: budget
        )
        known.withLockUnchecked { $0 = elements }
        return list
    }

    public func windowDigest() async -> UInt64 {
        guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid(),
              !lowercasedBlockedBundleIDs.contains(front.bundleIdentifier?.lowercased() ?? ""),
              let window = Self.focusedWindow(pid: front.processIdentifier) else { return 0 }
        var seen = ""
        var queue = [window]
        var index = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 0.08
        while index < queue.count, index < 150, ProcessInfo.processInfo.systemUptime < deadline {
            let node = Self.read(queue[index])
            index += 1
            // Never read what is in a password field, not even to hash it.
            let value = node.isSecure ? "" : (Self.copyAttr(queue[index - 1], kAXValueAttribute) as? String) ?? ""
            seen += "\(node.role)|\(node.title)|\(value.prefix(80))|\(node.frame?.debugDescription ?? "")\n"
            queue.append(contentsOf: node.children.prefix(max(0, 150 - queue.count)))
        }
        return DriveCoordinateMath.fnv1a64(seen)
    }

    public func element(at point: CGPoint, displayId: CGDirectDisplayID, displayBoundsCG: CGRect) async -> AXElementSnapshot? {
        guard AXIsProcessTrusted(), displayBoundsCG.width > 0, displayBoundsCG.height > 0 else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success, var element = found else { return nil }
        var node = Self.read(element)
        // The words on a button are often a child of it.
        if !Self.interactiveRoles.contains(node.role), let parent = Self.copyAttr(element, kAXParentAttribute),
           CFGetTypeID(parent) == AXUIElementGetTypeID() {
            let above = Self.read(unsafeDowncast(parent, to: AXUIElement.self))
            if Self.interactiveRoles.contains(above.role) && !node.isSecure {
                element = unsafeDowncast(parent, to: AXUIElement.self)
                node = above
            }
        }
        var label = node.label
        if label.isEmpty, node.role == "AXStaticText", !node.isSecure { label = (Self.copyAttr(element, kAXValueAttribute) as? String).map { String($0.prefix(80)) } ?? "" }
        let box = (node.frame ?? CGRect(origin: point, size: .zero)).intersection(displayBoundsCG)
        return AXElementSnapshot(
            ref: "@hit", role: node.role, subrole: node.subrole, title: node.isSecure ? "" : node.title,
            label: node.isSecure ? "[secure field]" : label,
            rect: NormalizedRect.clamped(
                x: ((box.isNull ? point.x : box.minX) - displayBoundsCG.minX) / displayBoundsCG.width,
                y: ((box.isNull ? point.y : box.minY) - displayBoundsCG.minY) / displayBoundsCG.height,
                width: (box.isNull ? 0 : box.width) / displayBoundsCG.width,
                height: (box.isNull ? 0 : box.height) / displayBoundsCG.height
            ),
            displayId: displayId, isSecure: node.isSecure
        )
    }

    /// The control the model named, only while it is still the same control in the app in front.
    private func resolve(ref: String?, label: String?, role: String?, pid: pid_t) -> Result<AXUIElement, AppError> {
        func missing(_ message: String) -> Result<AXUIElement, AppError> {
            .failure(AppError(code: .groundingFailed, userMessage: message, technicalDetail: ref.map { "ref=\($0)" }))
        }
        if let ref {
            guard let item = known.withLockUnchecked({ $0[ref] }), item.pid == pid else { return missing("That control is no longer there.") }
            AXUIElementSetMessagingTimeout(item.element, 0.5)
            guard Self.copyAttr(item.element, kAXRoleAttribute) as? String == item.role, Self.label(of: item.element) == item.label else {
                return missing("That control changed since Rot looked.")
            }
            return .success(item.element)
        }
        guard let label, !label.isEmpty else { return missing("No control was named.") }
        guard let found = Self.findElement(pid: pid, label: label, role: role) else {
            return missing("There isn't exactly one control called '\(label)'.")
        }
        return .success(found)
    }

    public func clickPoint(_ point: CGPoint, ref: String?) async -> Result<CGPoint, AppError> {
        guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() else {
            return .failure(AppError(code: .driveBlocked, userMessage: "Rot could not check what it would click."))
        }
        let pid = front.processIdentifier
        var target = point
        if let ref {
            switch resolve(ref: ref, label: nil, role: nil, pid: pid) {
            case .failure(let error): return .failure(error)
            case .success(let element):
                guard !Self.isSecure(element) else { return .failure(AppError(code: .driveBlocked, userMessage: "Rot never clicks password fields.")) }
                guard let frame = Self.frame(of: element), !frame.isEmpty else {
                    return .failure(AppError(code: .groundingFailed, userMessage: "That control has no place on screen."))
                }
                // A control larger than the screen, or partly off it, keeps the visible point it was seen at.
                if !frame.contains(point) { target = CGPoint(x: frame.midX, y: frame.midY) }
            }
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(target.x), Float(target.y), &hit) == .success, let hit else {
            return .failure(AppError(code: .groundingFailed, userMessage: "Rot could not check what is at that point, so it did not click."))
        }
        // Web content can live in a helper process, so its window is what shows which app it belongs to.
        var owners = [hit]
        if let window = Self.copyAttr(hit, kAXWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() {
            owners.append(unsafeDowncast(window, to: AXUIElement.self))
        }
        let belongs = owners.contains { var owner: pid_t = 0; return AXUIElementGetPid($0, &owner) == .success && owner == pid }
        guard belongs else {
            return .failure(AppError(code: .driveBlocked, userMessage: "Something from another app is covering that point, so Rot did not click."))
        }
        guard !Self.isSecure(hit) else { return .failure(AppError(code: .driveBlocked, userMessage: "Rot never clicks password fields.")) }
        return .success(target)
    }

    public func pressElement(ref: String?, label: String?, role: String?, pid: pid_t?) async -> Result<Void, AppError> {
        guard AXIsProcessTrusted() else {
            return .failure(AppError(code: .permissionDenied, userMessage: "Accessibility permission is required for AX actions."))
        }
        let targetPID = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        guard targetPID > 0, targetPID != getpid() else {
            return .failure(AppError(code: .driveBlocked, userMessage: "Refusing to press element in Rot itself."))
        }
        if let app = NSRunningApplication(processIdentifier: targetPID),
           let bundle = app.bundleIdentifier?.lowercased(),
           lowercasedBlockedBundleIDs.contains(bundle) || lowercasedOwnBundleIDs.contains(bundle) {
            return .failure(AppError(code: .driveBlocked, userMessage: "Refusing AX action on protected app \(bundle)."))
        }
        let element: AXUIElement
        switch resolve(ref: ref, label: label, role: role, pid: targetPID) {
        case .success(let found): element = found
        case .failure(let error): return .failure(error)
        }
        if Self.isSecure(element) {
            return .failure(AppError(code: .driveBlocked, userMessage: "Refusing to activate secure credential element."))
        }
        if copyEnabled(element) == false {
            return .failure(AppError(code: .groundingFailed, userMessage: "That control is turned off right now."))
        }
        AXUIElementSetMessagingTimeout(element, 1.5)
        let err = AXUIElementPerformAction(element, kAXPressAction as CFString)
        // An app that opens a dialog often answers late. The press happened, so the next look decides, never a second press.
        if err == .success || err == .cannotComplete { return .success(()) }
        return .failure(AppError(
            code: .groundingFailed,
            userMessage: "That control can't be pressed this way. A click may work.",
            technicalDetail: "AXError=\(err.rawValue)"
        ))
    }

    public func setElementValue(_ text: String, ref: String?, label: String?, role: String?, pid: pid_t?) async -> Result<Void, AppError> {
        guard AXIsProcessTrusted() else {
            return .failure(AppError(code: .permissionDenied, userMessage: "Accessibility permission is required for AX actions."))
        }
        if IsSecureEventInputEnabled() {
            return .failure(AppError(code: .driveBlocked, userMessage: "Refusing AX text entry while Secure Input is active."))
        }
        let targetPID = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        guard targetPID > 0, targetPID != getpid() else {
            return .failure(AppError(code: .driveBlocked, userMessage: "Refusing to edit element in Rot itself."))
        }
        if let app = NSRunningApplication(processIdentifier: targetPID),
           let bundle = app.bundleIdentifier?.lowercased(),
           lowercasedBlockedBundleIDs.contains(bundle) || lowercasedOwnBundleIDs.contains(bundle) {
            return .failure(AppError(code: .driveBlocked, userMessage: "Refusing AX action on protected app \(bundle)."))
        }

        let element: AXUIElement
        switch resolve(ref: ref, label: label, role: role, pid: targetPID) {
        case .success(let found): element = found
        case .failure(let error): return .failure(error)
        }
        if Self.isSecure(element) {
            return .failure(AppError(code: .driveBlocked, userMessage: "Refusing to write into AXSecureTextField."))
        }
        _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let err = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
        guard err == .success else {
            return .failure(AppError(
                code: .groundingFailed,
                userMessage: "That field can't be filled this way. Click it, then type.",
                technicalDetail: "AXError=\(err.rawValue)"
            ))
        }
        guard Self.copyAttr(element, kAXValueAttribute) as? String == text else {
            return .failure(AppError(code: .groundingFailed, userMessage: "The field does not show the new text. Look before trying again."))
        }
        return .success(())
    }

    public func pressMenuPath(_ path: [String], pid: pid_t?) async -> Result<Void, AppError> {
        guard AXIsProcessTrusted(), !path.isEmpty else {
            return .failure(AppError(code: .invalidInput, userMessage: "Menu path requires Accessibility access and non-empty steps."))
        }
        let targetPID = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        guard targetPID > 0, targetPID != getpid() else {
            return .failure(AppError(code: .driveBlocked, userMessage: "Refusing menu click on Rot itself."))
        }
        let app = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let bar = Self.copyAttr(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else {
            return .failure(AppError(code: .groundingFailed, userMessage: "Target app does not expose a menu bar."))
        }
        var current = unsafeDowncast(bar, to: AXUIElement.self)
        for (depth, segment) in path.enumerated() {
            let children = (Self.copyAttr(current, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            guard let next = children.first(where: {
                let title = (Self.copyAttr($0, kAXTitleAttribute) as? String) ?? ""
                return title.caseInsensitiveCompare(segment) == .orderedSame
            }) else {
                return .failure(AppError(code: .groundingFailed, userMessage: "Menu item '\(segment)' not found."))
            }
            if depth == path.count - 1 {
                if copyEnabled(next) == false {
                    return .failure(AppError(code: .groundingFailed, userMessage: "Menu item '\(segment)' is turned off right now."))
                }
                AXUIElementSetMessagingTimeout(next, 1.5)
                let err = AXUIElementPerformAction(next, kAXPressAction as CFString)
                return err == .success || err == .cannotComplete ? .success(()) : .failure(AppError(code: .groundingFailed, userMessage: "Menu item declined AXPress."))
            }
            if let submenu = (Self.copyAttr(next, kAXChildrenAttribute) as? [AXUIElement])?.first {
                current = submenu
            } else {
                current = next
            }
        }
        return .failure(AppError(code: .groundingFailed, userMessage: "Menu path ended unexpectedly."))
    }

    // MARK: - Synchronous AX helpers (never leak AXUIElement across actor boundaries)

    private static func copyAttr(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
    }

    private func copyEnabled(_ element: AXUIElement) -> Bool? { Self.copyAttr(element, kAXEnabledAttribute) as? Bool }

    private static func label(of element: AXUIElement) -> String {
        let title = (copyAttr(element, kAXTitleAttribute) as? String) ?? ""
        return title.isEmpty ? (copyAttr(element, kAXDescriptionAttribute) as? String) ?? "" : title
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = copyAttr(element, kAXPositionAttribute), let extent = copyAttr(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(unsafeDowncast(position, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeDowncast(extent, to: AXValue.self), .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func readFocusedWindowTitle(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.06)
        guard let win = copyAttr(app, kAXFocusedWindowAttribute) ?? copyAttr(app, kAXMainWindowAttribute),
              CFGetTypeID(win) == AXUIElementGetTypeID() else { return nil }
        return copyAttr(unsafeDowncast(win, to: AXUIElement.self), kAXTitleAttribute) as? String
    }

    private static func isSecure(_ element: AXUIElement) -> Bool {
        let role = (copyAttr(element, kAXRoleAttribute) as? String)?.lowercased() ?? ""
        let subrole = (copyAttr(element, kAXSubroleAttribute) as? String)?.lowercased() ?? ""
        return role.contains("secure") || subrole.contains("secure")
    }

    /// One element's attributes, fetched in a single round trip to the app.
    private struct Node {
        var role = ""
        var subrole: String?
        var title = ""
        var desc = ""
        var enabled = true
        var focused = false
        var frame: CGRect?
        var children: [AXUIElement] = []
        var failed = false

        var label: String { title.isEmpty ? desc : title }
        var isSecure: Bool { role.lowercased().contains("secure") || (subrole?.lowercased().contains("secure") ?? false) }
    }

    private static func read(_ element: AXUIElement) -> Node {
        AXUIElementSetMessagingTimeout(element, 0.06)
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute,
                     kAXFocusedAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute]
        var raw: CFArray?
        var node = Node()
        let error = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(), &raw)
        // A missing attribute arrives as an error value, which fails every cast below.
        guard error == .success, let values = raw as? [AnyObject], values.count == names.count else {
            node.failed = error == .cannotComplete
            return node
        }
        node.role = values[0] as? String ?? ""
        node.subrole = values[1] as? String
        node.title = values[2] as? String ?? ""
        node.desc = values[3] as? String ?? ""
        node.enabled = values[4] as? Bool ?? true
        node.focused = values[5] as? Bool ?? false
        var origin = CGPoint.zero, size = CGSize.zero
        if CFGetTypeID(values[6]) == AXValueGetTypeID(), CFGetTypeID(values[7]) == AXValueGetTypeID(),
           AXValueGetValue(unsafeDowncast(values[6], to: AXValue.self), .cgPoint, &origin),
           AXValueGetValue(unsafeDowncast(values[7], to: AXValue.self), .cgSize, &size) {
            node.frame = CGRect(origin: origin, size: size)
        }
        node.children = values[8] as? [AXUIElement] ?? []
        return node
    }

    private static func focusedWindow(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.06)
        guard let window = copyAttr(app, kAXFocusedWindowAttribute) ?? copyAttr(app, kAXMainWindowAttribute),
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(window, to: AXUIElement.self)
    }

    /// Lower is listed first and dropped last. Password fields are never dropped.
    private static func rank(_ node: Node) -> Int {
        if node.isSecure || node.focused { return 0 }
        switch node.role {
        case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox": return 1
        case "AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXTab", "AXMenuItem": return 2
        default: return 3
        }
    }

    private static func walkTree(
        pid: pid_t,
        displayId: CGDirectDisplayID,
        displayBoundsCG: CGRect,
        maxNodes: Int,
        budget: TimeInterval
    ) -> ([AXElementSnapshot], [String: Known]) {
        guard let window = focusedWindow(pid: pid), displayBoundsCG.width > 0, displayBoundsCG.height > 0 else { return ([], [:]) }
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        var queue = [window]
        var index = 0, stalls = 0
        var found: [(node: Node, element: AXUIElement, box: CGRect)] = []

        while index < queue.count, index < 800, stalls < 4, ProcessInfo.processInfo.systemUptime < deadline {
            let item = queue[index]
            index += 1
            let node = read(item)
            stalls = node.failed ? stalls + 1 : 0
            if interactiveRoles.contains(node.role), let frame = node.frame {
                let box = frame.intersection(displayBoundsCG)
                if !box.isNull, !box.isEmpty { found.append((node, item, box)) }
            }
            queue.append(contentsOf: node.children.prefix(max(0, 800 - queue.count)))
        }

        var elements: [String: Known] = [:]
        let kept = found.enumerated()
            .sorted { (rank($0.element.node), $0.offset) < (rank($1.element.node), $1.offset) }
            .prefix(maxNodes).map(\.element)
        let results = kept.enumerated().map { number, entry -> AXElementSnapshot in
            let (node, item, box) = entry
            var names: CFArray?
            let inTime = ProcessInfo.processInfo.systemUptime < deadline
            let actions = inTime && AXUIElementCopyActionNames(item, &names) == .success ? names as? [String] ?? [] : []
            let ref = "@e\(number + 1)"
            elements[ref] = Known(element: item, pid: pid, role: node.role, label: node.label)
            return AXElementSnapshot(
                ref: ref,
                role: node.role,
                subrole: node.subrole,
                title: node.title,
                label: node.isSecure ? "[secure field]" : node.label,
                rect: NormalizedRect.clamped(
                    x: (box.minX - displayBoundsCG.minX) / displayBoundsCG.width,
                    y: (box.minY - displayBoundsCG.minY) / displayBoundsCG.height,
                    width: box.width / displayBoundsCG.width,
                    height: box.height / displayBoundsCG.height
                ),
                displayId: displayId,
                enabled: node.enabled,
                focused: node.focused,
                isSecure: node.isSecure,
                supportedActions: actions
            )
        }
        return (results, elements)
    }

    private static func findElement(pid: pid_t, label: String?, role: String?) -> AXUIElement? {
        guard let label, !label.isEmpty else { return nil }
        let target = label.lowercased()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.06)
        guard let rawWin = copyAttr(app, kAXFocusedWindowAttribute) ?? copyAttr(app, kAXMainWindowAttribute),
              CFGetTypeID(rawWin) == AXUIElementGetTypeID() else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        var queue: [AXUIElement] = [unsafeDowncast(rawWin, to: AXUIElement.self)]
        var index = 0
        var match: AXUIElement?
        while index < queue.count, index < 800, ProcessInfo.processInfo.systemUptime < deadline {
            let item = queue[index]
            index += 1
            let itemRole = (copyAttr(item, kAXRoleAttribute) as? String) ?? ""
            let title = ((copyAttr(item, kAXTitleAttribute) as? String) ?? "").lowercased()
            let desc = ((copyAttr(item, kAXDescriptionAttribute) as? String) ?? "").lowercased()
            let roleMatches = role == nil || itemRole.caseInsensitiveCompare(role!) == .orderedSame
            if roleMatches && (title == target || desc == target) {
                // Two controls with one name are a guess, not a target.
                guard match == nil else { return nil }
                match = item
            }
            if queue.count < 800, let children = copyAttr(item, kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children.prefix(800 - queue.count))
            }
        }
        return index < queue.count ? nil : match
    }
}

/// Optional Layer 2 browser automation hook (Playwright/CDP sidecar or attached MV3 tab).
public protocol BrowserActionProviding: Sendable {
    var isAttached: Bool { get async }
    func currentURLOrigin() async -> String?
    func click(ref: String?, label: String?, point: NormalizedPoint?) async -> Result<Void, AppError>
    func fill(ref: String?, label: String?, text: String) async -> Result<Void, AppError>
    func navigate(url: URL) async -> Result<Void, AppError>
}
