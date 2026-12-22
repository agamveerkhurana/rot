import AppKit
import RotCore
import RotDrive
@testable import RotRuntime
import RotVision
import CoreGraphics
import Foundation

/// The practice window from Tests/ControlTarget, drawn on a picture. It reacts to steps like the real one, and nothing on the Mac is touched.
actor PaperWindow: GroundingVision, AXActionProviding, EventSink {
    private struct Item { let name: String, role: String, box: CGRect }
    private static let items = [
        Item(name: "Name", role: "AXTextField", box: CGRect(x: 370, y: 160, width: 260, height: 26)),
        Item(name: "Greet", role: "AXButton", box: CGRect(x: 460, y: 210, width: 80, height: 28)),
        Item(name: "Send", role: "AXButton", box: CGRect(x: 460, y: 260, width: 80, height: 28))
    ]
    private static let screen = CGRect(x: 0, y: 0, width: 1000, height: 500)

    nonisolated let sessionTag: Int64 = 4243
    private(set) var received: [String] = []
    private var text = "", focused = false, selected = false, looks = 0
    private let other = FakeVision()

    private func act(at point: CGPoint) {
        guard let item = Self.items.first(where: { $0.box.contains(point) }) else { return }
        switch item.name {
        case "Name": focused = true
        case "Greet": received.append("Hello \(text)")
        default: received.append("SENT")
        }
    }

    private func put(_ words: String) {
        text = selected ? words : text + words
        selected = false
    }

    private func item(_ ref: String?) -> Item? {
        ref.flatMap { Int($0.dropFirst(2)) }.map { $0 - looks * 10 }.flatMap { Self.items.indices.contains($0) ? Self.items[$0] : nil }
    }

    private func picture() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 800, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        func fill(_ box: CGRect, _ color: NSColor, _ words: String = "", _ ink: NSColor = .black) {
            let box = CGRect(x: box.minX * 1.6, y: 800 - box.maxY * 1.6, width: box.width * 1.6, height: box.height * 1.6)
            color.setFill()
            NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
            (words as NSString).draw(at: CGPoint(x: box.minX + 12, y: box.minY + 9), withAttributes: [.font: NSFont.systemFont(ofSize: 20), .foregroundColor: ink])
        }
        fill(Self.screen, .systemTeal)
        fill(CGRect(x: 240, y: 90, width: 520, height: 300), .windowBackgroundColor)
        fill(CGRect(x: 240, y: 90, width: 520, height: 28), .lightGray, "                                      Rot Practice")
        fill(CGRect(x: 400, y: 124, width: 200, height: 26), .windowBackgroundColor, "Rot practice window")
        fill(Self.items[0].box, .white, text.isEmpty ? "Name" : text, text.isEmpty ? .lightGray : .black)
        for item in Self.items.dropFirst() { fill(item.box, .controlAccentColor, item.name, .white) }
        fill(CGRect(x: 420, y: 310, width: 180, height: 26), .windowBackgroundColor, received.last ?? "Nothing yet")
        return rep.representation(using: .jpeg, properties: [:])!
    }

    // MARK: Screen
    func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode) async throws -> CapturedFrame {
        CapturedFrame(envelope: CaptureEnvelope(displayId: CGMainDisplayID(), logicalFrameCG: Self.screen, capturePixels: PixelSize(width: 2000, height: 1000)!,
                                                backingScaleFactor: 2, windowId: 42, bundleId: "com.example.app"), jpegData: picture(), ocrSummary: nil)
    }
    func capture(displayId: CGDirectDisplayID?, mode: ScreenContextMode, origin: AmbientOrigin?) async throws -> CapturedFrame { try await capture(displayId: displayId, mode: mode) }
    func ground(target: String, in frame: CapturedFrame) async throws -> [GroundCandidate] { [] }
    func prepareGroundingBundle(query: String, for frame: CapturedFrame) async -> GroundingBundle? { nil }
    func zoomCrop(for frame: CapturedFrame, around rect: NormalizedRect, reasons: [ZoomTriggerReason]) async -> Pass2ROIPayload? { nil }
    nonisolated func makeTracker() -> AnchorTracker { other.makeTracker() }
    func keyframe(for displayId: CGDirectDisplayID) async -> MasterCaptureRecord? { nil }
    nonisolated func isCurrent(_ frame: CaptureEnvelope, origin: AmbientOrigin) -> Bool { true }
    func trackingFrame(for frame: CaptureEnvelope) async throws -> MasterCaptureRecord { throw AppError(code: .captureFailed, userMessage: "Not followed") }
    func forgetFrames() async {}
    func warmUp() async {}

    // MARK: Controls
    func frontmostWindow() async -> FrontmostWindowInfo? {
        FrontmostWindowInfo(pid: 1, bundleId: "com.example.app", appName: "Rot Practice", windowTitle: "Rot Practice")
    }
    func clickPoint(_ point: CGPoint, ref: String?) async -> Result<CGPoint, AppError> { .success(item(ref).map { CGPoint(x: $0.box.midX, y: $0.box.midY) } ?? point) }
    func enableManualAccessibility(pid: pid_t, bundleId: String?) async {}
    func snapshotElements(displayId: CGDirectDisplayID, displayBoundsCG: CGRect, maxNodes: Int) async -> [RotDrive.AXElementSnapshot] {
        looks += 1
        return Self.items.enumerated().map { index, item in
            .init(ref: "@e\(looks * 10 + index)", role: item.role, label: item.name,
                  rect: .clamped(x: item.box.minX / 1000, y: item.box.minY / 500, width: item.box.width / 1000, height: item.box.height / 500),
                  displayId: displayId, focused: index == 0 && focused)
        }
    }
    func pressElement(ref: String?, label: String?, role: String?, pid: pid_t?) async -> Result<Void, AppError> {
        guard let item = item(ref) else { return .failure(AppError(code: .invalidInput, userMessage: "That control is gone.")) }
        act(at: CGPoint(x: item.box.midX, y: item.box.midY))
        return .success(())
    }
    func setElementValue(_ text: String, ref: String?, label: String?, role: String?, pid: pid_t?) async -> Result<Void, AppError> {
        guard item(ref)?.name == "Name" else { return .failure(AppError(code: .invalidInput, userMessage: "That control is gone.")) }
        self.text = text
        return .success(())
    }
    func pressMenuPath(_ path: [String], pid: pid_t?) async -> Result<Void, AppError> { .failure(AppError(code: .invalidInput, userMessage: "No such menu.")) }

    // MARK: Mouse and keyboard
    var currentMouseLocation: CGPoint { .zero }
    var isSecureInputEnabled: Bool { false }
    func displayBounds(for displayId: CGDirectDisplayID) async -> (bounds: CGRect, scale: Double)? { (Self.screen, 2) }
    func moveCursor(to point: CGPoint, displayId: CGDirectDisplayID, glideSteps: Int, durationMs: Int, isCancelled: @escaping @Sendable () -> Bool, onFrame: (@Sendable (CursorGlideSample) -> Void)?) async throws {
        try? await Task.sleep(for: .milliseconds(durationMs))
    }
    func click(at point: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, clickCount: Int, holdMs: Int) async throws {
        act(at: point)
        if clickCount > 1, focused { selected = true }
    }
    func drag(from start: CGPoint, to end: CGPoint, displayId: CGDirectDisplayID, button: DriveMouseButton, durationMs: Int, isCancelled: @escaping @Sendable () -> Bool) async throws {}
    func scroll(at point: CGPoint?, displayId: CGDirectDisplayID, dx: Double, dy: Double, unit: DriveScrollUnit, ticks: Int, isCancelled: @escaping @Sendable () -> Bool) async throws {}
    func typeText(_ text: String, preferClipboard: Bool, isCancelled: @escaping @Sendable () -> Bool) async throws { if focused { put(text) } }
    func pressHotkey(key: String, modifiers: [String]) async throws {
        switch key.lowercased() {
        case "a" where !modifiers.isEmpty: selected = true
        case "delete", "backspace": text = selected ? "" : String(text.dropLast()); selected = false
        default: break
        }
    }
    func releaseAllInputs() async {}
}
