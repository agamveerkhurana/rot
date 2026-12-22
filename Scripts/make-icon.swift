// Draws App/AppIcon.icns. Run from the project root: swift Scripts/make-icon.swift
import AppKit

func draw(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)

    // Standard macOS icon grid: an 824 pt tile centred in 1024.
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSGradient(starting: NSColor(srgbRed: 0.16, green: 0.36, blue: 0.98, alpha: 1),
               ending: NSColor(srgbRed: 0.35, green: 0.72, blue: 1, alpha: 1))!.draw(in: tile, angle: 90)

    NSColor.white.set()
    let tip = NSPoint(x: 400, y: 640)
    for degrees in [45.0, 90, 135, 180, 225] {
        let angle = degrees * .pi / 180
        let ray = NSBezierPath()
        ray.lineWidth = 44
        ray.lineCapStyle = .round
        ray.move(to: NSPoint(x: tip.x + 95 * cos(angle), y: tip.y + 95 * sin(angle)))
        ray.line(to: NSPoint(x: tip.x + 175 * cos(angle), y: tip.y + 175 * sin(angle)))
        ray.stroke()
    }
    let arrow = NSBezierPath()
    arrow.move(to: tip)
    for (x, y) in [(400, 236), (500, 326), (566, 180), (650, 218), (584, 360), (716, 368)] {
        arrow.line(to: NSPoint(x: x, y: y))
    }
    arrow.close()
    arrow.lineWidth = 36
    arrow.lineJoinStyle = .round
    arrow.fill()
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }
for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: folder.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: folder.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let task = try Process.run(URL(fileURLWithPath: "/usr/bin/iconutil"),
                           arguments: ["-c", "icns", folder.path, "-o", "App/AppIcon.icns"])
task.waitUntilExit()
exit(task.terminationStatus)
