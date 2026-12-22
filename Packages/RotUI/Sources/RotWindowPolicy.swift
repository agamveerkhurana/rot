import AppKit

/// Keeps automated runs from putting windows on the user's screen.
@MainActor
public enum RotWindowPolicy {
    public static var isHeadless = false
    /// Puts panels on screen fully see-through and click-through, for checks that need a real window.
    public static var drawsInvisibly = false
}

extension NSWindow {
    @MainActor
    func rotOrderFront(makeKey: Bool = false) {
        if RotWindowPolicy.drawsInvisibly {
            alphaValue = 0.01
            ignoresMouseEvents = true
            orderFrontRegardless()
            return
        }
        guard !RotWindowPolicy.isHeadless else { return }
        if makeKey { makeKeyAndOrderFront(nil) } else { orderFrontRegardless() }
    }
}
