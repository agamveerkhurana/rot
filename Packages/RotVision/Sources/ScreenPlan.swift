import AppKit
import RotCore
import CoreGraphics
import Foundation

/// What one look at a display may show. Every window is judged by itself, so a window that must stay hidden
/// is painted over and never costs the user the rest of the screen.
public struct ScreenPlan: Sendable, Equatable {
    /// Ordinary windows with some part showing, front to back. These still need a check for sites and password fields.
    public let toCheck: [WindowMetadata]
    /// Windows of blocked apps. Never captured.
    public internal(set) var blocked: [WindowMetadata]
    /// Rot's own windows, and ordinary windows completely behind another one. Left out without a trace.
    public let unseen: [WindowMetadata]
    /// All windows, front to back.
    public let all: [WindowMetadata]
    /// Pieces of another window, by the window they belong to. A full-screen browser's toolbar is one.
    public private(set) var pieces: [CGWindowID: CGWindowID] = [:]

    /// `windows` are front to back.
    public init(windows: [WindowMetadata], display: CGRect, own: Set<String>, blockedBundles: Set<String>) {
        var toCheck: [WindowMetadata] = [], blocked: [WindowMetadata] = [], unseen: [WindowMetadata] = [], above: [CGRect] = []
        for window in windows {
            let bundle = window.bundleId?.lowercased()
            if window.ownerPid == getpid() || bundle.map(own.contains) == true { unseen.append(window); continue }
            let isOrdinary = window.layer == 0
            if isOrdinary, above.contains(where: { $0.contains(window.frameCG.intersection(display)) }) {
                (bundle.map(blockedBundles.contains) == true ? { blocked.append(window) } : { unseen.append(window) })()
                continue
            }
            // An ordinary window whose app has no identity can't be checked against the blocklist.
            if bundle.map(blockedBundles.contains) == true || (isOrdinary && bundle == nil) { blocked.append(window) }
            else if isOrdinary { toCheck.append(window) }
            if isOrdinary { above.append(window.frameCG) }
        }
        all = windows
        self.toCheck = toCheck
        self.blocked = blocked
        self.unseen = unseen
    }

    /// Finds the windows Accessibility did not list. Each one inside a listed window of the same app is a piece of it.
    /// Returns the rest, which nothing vouches for.
    mutating func attachPieces(listed: [WindowMetadata]) -> [WindowMetadata] {
        toCheck.filter { window in
            guard !listed.contains(where: { $0.windowId == window.windowId }) else { return false }
            let host = listed.first { $0.ownerPid == window.ownerPid && $0.frameCG.insetBy(dx: -2, dy: -2).contains(window.frameCG) }
            pieces[window.windowId] = host?.windowId
            return host == nil
        }
    }

    /// Whether `other`, which is in front, hides part of `window` from the user.
    private func covers(_ other: WindowMetadata, _ window: WindowMetadata) -> Bool {
        other.layer == 0 && pieces[other.windowId] != window.windowId && !unseen.contains(other)
    }

    /// The part of a window that is not behind another one.
    public func showing(_ window: WindowMetadata) -> CGPath {
        var area = CGPath(rect: window.frameCG, transform: nil)
        for other in all {
            if other.windowId == window.windowId { break }
            if covers(other, window) { area = area.subtracting(CGPath(rect: other.frameCG, transform: nil)) }
        }
        return area
    }

    public func isShowing(_ point: CGPoint, of window: WindowMetadata) -> Bool {
        for other in all {
            if other.windowId == window.windowId { return true }
            if covers(other, window), other.frameCG.contains(point) { return false }
        }
        return false
    }

    /// The ordinary window seen at a point, or nil on the desktop.
    public func window(at point: CGPoint) -> WindowMetadata? {
        guard let top = all.first(where: { $0.layer == 0 && !unseen.contains($0) && $0.frameCG.contains(point) }) else { return nil }
        return pieces[top.windowId].flatMap { id in all.first { $0.windowId == id } } ?? top
    }
}

extension ScreenCaptureEngine {
    /// Every on-screen window that touches the display, front to back, including the Dock and the menu bar.
    public static func windows(on displayId: CGDirectDisplayID) -> [WindowMetadata] {
        let area = CGDisplayBounds(displayId)
        guard CGDisplayIsActive(displayId) != 0,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        var bundles: [pid_t: String?] = [:]
        return list.compactMap { item in
            guard let pid = item[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = item[kCGWindowLayer as String] as? Int,
                  let id = item[kCGWindowNumber as String] as? CGWindowID,
                  let raw = item[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: raw),
                  rect.intersects(area), item[kCGWindowAlpha as String] as? Double != 0 else { return nil }
            let bundle: String?
            if let known = bundles[pid] { bundle = known } else {
                bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                bundles[pid] = bundle
            }
            return WindowMetadata(windowId: id, ownerPid: pid, bundleId: bundle, title: item[kCGWindowName as String] as? String,
                                  layer: layer, frameCG: rect)
        }
    }
}
