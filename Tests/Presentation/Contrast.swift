import AppKit

// Run with the presentation fixture folder. Measurements use points in the 320pt
// sharing prompt. Sample interior glyph pixels, excluding the edges of strokes.
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
func linear(_ value: CGFloat) -> CGFloat {
    value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
}
func measure(_ image: NSBitmapImageRep, name: String, x: Range<Int>, y: Range<Int>) -> Double {
    let scale = image.pixelsWide / 320
    precondition(scale > 0 && scale * 320 == image.pixelsWide)
    var values: [CGFloat] = []
    for row in y.lowerBound * scale ..< y.upperBound * scale {
        for column in x.lowerBound * scale ..< x.upperBound * scale {
            let color = image.colorAt(x: column, y: row)!.usingColorSpace(.sRGB)!
            precondition(color.alphaComponent > 0.99, name)
            let red = linear(color.redComponent) * 0.2126
            let green = linear(color.greenComponent) * 0.7152
            let blue = linear(color.blueComponent) * 0.0722
            values.append(red + green + blue)
        }
    }
    values.sort()
    // Guard against isolated extreme pixels. Enough glyph interiors must remain
    // at both display scales for this fixed synthetic English fixture.
    let trim = values.count / 100
    return Double((values[values.count - 1 - trim] + 0.05) / (values[trim] + 0.05))
}
var passed = true
for style in ["light", "dark", "system"] {
    for shape in ["floating", "notch"] {
        let file = "share-\(style)-\(shape).png"
        let data = try Data(contentsOf: folder.appendingPathComponent(file))
        let image = NSBitmapImageRep(data: data)!
        let offset = shape == "notch" ? 28 : 0
        let probes = [
            ("heading", 39..<157, 17..<33),
            ("screen badge", 257..<301, 18..<32),
            ("destination", 80..<289, 45..<61),
            ("row label", 14..<65, 66..<82),
            ("cancel", 76..<122, 271..<285),
            ("allow session", 136..<218, 271..<285),
            ("allow once", 234..<300, 271..<285)
        ]
        for (name, x, y) in probes {
            let range = (y.lowerBound + offset)..<(y.upperBound + offset)
            let ratio = measure(image, name: name, x: x, y: range)
            print(file, name, String(format: "%.2f", ratio))
            if ratio < 4.5 { passed = false }
        }
    }
}
exit(passed ? 0 : 1)
