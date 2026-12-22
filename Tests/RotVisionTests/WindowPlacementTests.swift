import CoreGraphics
import Testing
@testable import RotVision

/// What one look shows and hides. Each window is judged by itself.
@Suite("Window placement")
struct WindowPlacementTests {
    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return Array(bytes[0..<3])
    }

    private let display = CGRect(x: 0, y: 0, width: 1000, height: 600)

    private func window(_ id: CGWindowID, _ bundle: String?, pid: pid_t = 9, layer: Int = 0, _ frame: CGRect) -> WindowMetadata {
        WindowMetadata(windowId: id, ownerPid: pid, bundleId: bundle, title: "Sample", layer: layer, frameCG: frame)
    }

    private func plan(_ windows: [WindowMetadata]) -> ScreenPlan {
        ScreenPlan(windows: windows, display: display, own: ["test.rot"], blockedBundles: ["test.secret"])
    }

    @Test func aCoverHidesExactlyItsPlaceOnTheDisplay() throws {
        // A second display to the left, at twice the resolution.
        let display = CGRect(x: -1000, y: 100, width: 1000, height: 600)
        let ctx = CGContext(data: nil, width: 2000, height: 1200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 2000, height: 1200))
        let area = CGPath(rect: CGRect(x: -690, y: 260, width: 20, height: 20), transform: nil)
        let covered = try #require(PrivacyRedactor.cover(ctx.makeImage()!, areas: [area], displayFrameCG: display))
        #expect(covered.width == 2000 && covered.height == 1200)
        #expect(pixel(covered, 640, 340)[2] < 60)           // (310+10) x 2, (160+10) x 2
        #expect(pixel(covered, 616, 340)[2] > 200 && pixel(covered, 640, 364)[2] > 200)
    }

    @Test func aBlockedAppIsHiddenWithoutLosingTheRest() {
        let shown = window(1, "test.notes", CGRect(x: 0, y: 0, width: 500, height: 500))
        let secret = window(2, "test.secret", pid: 10, CGRect(x: 400, y: 0, width: 500, height: 500))
        let nameless = window(3, nil, pid: 11, CGRect(x: 0, y: 500, width: 90, height: 90))
        let dock = window(4, "com.apple.dock", pid: 12, layer: 20, display)
        let plan = plan([dock, shown, secret, nameless])
        #expect(plan.toCheck == [shown] && plan.blocked == [secret, nameless])
        // Only the part that is not behind the notes window needs covering.
        #expect(plan.showing(secret).contains(CGPoint(x: 600, y: 100)) && !plan.showing(secret).contains(CGPoint(x: 450, y: 100)))
        #expect(plan.window(at: CGPoint(x: 450, y: 100)) == shown && plan.window(at: CGPoint(x: 950, y: 550)) == nil)
    }

    @Test func blockedWindowsStayBlockedBehindOthersAndOnOtherLayers() {
        let front = window(1, "test.notes", display), behind = window(2, "test.secret", pid: 10, CGRect(x: 5, y: 5, width: 50, height: 50))
        let floating = window(3, "test.secret", pid: 10, layer: 8, CGRect(x: 80, y: 80, width: 50, height: 50))
        #expect(Set(plan([floating, front, behind]).blocked.map(\.windowId)) == [2, 3])
    }

    /// Chrome draws its toolbar in a second window when it is full screen. Every question used to fail there.
    @Test func aFullScreenBrowserToolbarBelongsToItsPage() {
        let toolbar = window(1, "com.google.Chrome", CGRect(x: 0, y: 0, width: 1000, height: 115)), page = window(2, "com.google.Chrome", display)
        var plan = plan([toolbar, page])
        #expect(plan.attachPieces(listed: [page]).isEmpty)
        #expect(plan.window(at: CGPoint(x: 10, y: 10)) == page && plan.isShowing(CGPoint(x: 10, y: 10), of: page))
        // Nothing vouches for a window of another app, or one outside every window that was read.
        let stray = window(3, "com.google.Chrome", CGRect(x: 900, y: 500, width: 300, height: 300)), other = window(4, "test.other", pid: 7, CGRect(x: 1, y: 1, width: 9, height: 9))
        var mixed = self.plan([stray, other, page])
        #expect(Set(mixed.attachPieces(listed: [page]).map(\.windowId)) == [3, 4])
    }

    @Test func addressSuggestionsBelongToThePageButASignInWindowDoesNot() {
        func read(_ id: CGWindowID, _ frame: CGRect, standard: Bool, address: String?) -> AXGroundingProvider.WindowRead {
            let window = window(id, "com.google.Chrome", frame)
            return .init(window: window, tree: AXTreeSnapshot(windowId: id, ownerPid: 9, windowTitleHash: nil, elements: [], secureFieldRectsCG: []),
                         address: address, isFocused: false, isStandard: standard)
        }
        let page = read(1, display, standard: true, address: "https://example.com"), box = CGRect(x: 99, y: 58, width: 500, height: 300)
        #expect(read(2, box, standard: false, address: nil).host(in: [page])?.window == page.window)
        #expect(read(3, box, standard: true, address: nil).host(in: [page]) == nil)
    }
}
