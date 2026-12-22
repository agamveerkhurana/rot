import AppKit
import RotCore
import SceneKit

/// Materials, the lighting environment and the contact shadow, all drawn in code.
@MainActor
enum Model3DStudio {
    static func color(_ text: String) -> NSColor {
        let parsed = NSColor.live(text)?.usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0.6, green: 0.64, blue: 0.7, alpha: 1)
        // Pure black swallows its own shape, above all on a dark desktop.
        let floor: CGFloat = 0.14
        let lift = { (c: CGFloat) in floor + c * (1 - floor) }
        return NSColor(srgbRed: lift(parsed.redComponent), green: lift(parsed.greenComponent), blue: lift(parsed.blueComponent), alpha: 1)
    }

    static func material(_ part: ModelPart) -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .physicallyBased
        let (metalness, roughness): (Double, Double) = switch part.finish {
        case .matte: (0, 0.85)
        case .plastic: (0, 0.38)
        case .metal: (0.82, 0.34)
        case .glass: (0.1, 0.06)
        case .glow: (0, 0.6)
        }
        material.metalness.contents = NSNumber(value: metalness)
        material.roughness.contents = NSNumber(value: roughness)
        paint(material, part, grey: 0, alpha: part.finish == .glass ? 0.4 : 1)
        return material
    }

    /// `grey` washes the colour out for parts that are stepping back.
    static func paint(_ material: SCNMaterial, _ part: ModelPart, grey: CGFloat, alpha: CGFloat, bulk: Bool = false) {
        let base = color(part.color)
        // A middle slate recedes on a white page and on a dark desktop alike.
        let slate = NSColor(srgbRed: 0.5, green: 0.53, blue: 0.6, alpha: 1)
        let shade = base.blended(withFraction: min(1, max(0, grey)) * 0.9, of: slate) ?? base
        material.diffuse.contents = shade
        let glows = part.finish == .glow
        material.emission.contents = glows ? shade.blended(withFraction: 0.35 + grey * 0.5, of: .black) : NSColor.black
        // Lit reflections ignore transparency and turn a shell milky, so see-through parts are shaded by hand.
        let through = alpha < 0.96
        material.lightingModel = through ? .constant : .physicallyBased
        material.shaderModifiers = through ? [.fragment: shell] : nil
        material.setValue(NSNumber(value: Double(min(1, max(0, alpha)))), forKey: "shellAlpha")
        // Big blocks and faded parts stay an even tint: no bright rim, no gleam.
        material.setValue(NSNumber(value: bulk ? 0 : Double(max(0, 1 - grey))), forKey: "shellShine")
        material.transparencyMode = through ? .dualLayer : .aOne
        material.isDoubleSided = through
        material.writesToDepthBuffer = !through
    }

    /// Clear face on, a little denser towards its edges, with one soft gleam.
    /// SceneKit premultiplies in linear light and then encodes, which leaves see-through pixels brighter than their
    /// alpha allows: the desktop behind then glows through them. The colour is premultiplied as encoded instead.
    private static let shell = """
        #pragma arguments
        float shellAlpha;
        float shellShine;
        #pragma transparent
        #pragma body
        float3 n = normalize(_surface.normal);
        float rim = pow(1.0 - saturate(abs(dot(n, normalize(_surface.view)))), 2.0);
        float lit = 0.62 + 0.42 * saturate(dot(n, normalize(float3(-0.4, 0.75, 0.5))) * 0.5 + 0.5);
        float gleam = pow(saturate(dot(n, normalize(float3(-0.25, 0.45, 0.86)))), 40.0) * 0.3 * shellShine;
        float a = saturate(shellAlpha * (1.0 + 0.2 * shellShine + rim * (0.3 + 1.2 * shellShine) + gleam));
        float3 c = saturate(_surface.diffuse.rgb * lit + gleam);
        float3 e = mix(c * 12.92, 1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, step(float3(0.0031308), c)) * a;
        float3 premultiplied = mix(e / 12.92, pow((e + 0.055) / 1.055, float3(2.4)), step(float3(0.04045), e));
        _output.color = float4(premultiplied, a);
        """

    /// Fades the outer rim of the panel, so nothing that reaches it ends in a hard cut.
    static func edges(_ size: CGSize) -> CGImage? {
        let width = max(2, Int(size.width)), height = max(2, Int(size.height))
        func ramp(_ i: Int, _ count: Int) -> Double {
            let t = min(1, Double(min(i, count - 1 - i)) / 30)
            return t * t * (3 - 2 * t)
        }
        let across = (0..<width).map { ramp($0, width) }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let down = ramp(y, height)
            for x in 0..<width { pixels[(y * width + x) * 4 + 3] = UInt8(across[x] * down * 255) }
        }
        return image(pixels, width, height)
    }

    /// A photographer's room as an equirectangular map: pale ceiling, two soft boxes, a darker floor.
    static let environment: CGImage? = {
        let width = 256, height = 128
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let stops: [(Double, SIMD3<Double>)] = [(0, [0.98, 0.99, 1]), (0.38, [0.68, 0.74, 0.84]), (0.52, [0.52, 0.54, 0.58]),
                                                (0.62, [0.30, 0.28, 0.28]), (1, [0.16, 0.14, 0.14])]
        func box(_ u: Double, _ v: Double, _ cu: Double, _ cv: Double, _ wu: Double, _ wv: Double) -> Double {
            var du = abs(u - cu)
            du = min(du, 1 - du)
            let x = max(0, 1 - pow(du / wu, 4)), y = max(0, 1 - pow(abs(v - cv) / wv, 4))
            return x * y
        }
        for row in 0..<height {
            let v = Double(row) / Double(height - 1)
            let upper = stops.firstIndex { $0.0 >= v } ?? stops.count - 1
            let lower = max(0, upper - 1)
            let t = upper == lower ? 0 : (v - stops[lower].0) / (stops[upper].0 - stops[lower].0)
            let sky = stops[lower].1 + (stops[upper].1 - stops[lower].1) * t
            for column in 0..<width {
                let u = Double(column) / Double(width)
                let light = box(u, v, 0.14, 0.3, 0.09, 0.17) * 0.9 + box(u, v, 0.62, 0.36, 0.05, 0.22) * 0.7 + box(u, v, 0.86, 0.22, 0.1, 0.09) * 0.5
                let c = sky + SIMD3(repeating: light)
                let i = (row * width + column) * 4
                for k in 0..<3 { pixels[i + k] = UInt8(min(255, c[k] * 255)) }
            }
        }
        return image(pixels, width, height)
    }()

    /// Footprints in the unit square with how strongly each presses, blurred into one soft pool.
    static func shadow(_ footprints: [(CGRect, Double)]) -> CGImage? {
        let n = 96
        var field = [Double](repeating: 0, count: n * n)
        for (rect, weight) in footprints {
            func span(_ low: Double, _ high: Double) -> ClosedRange<Int> {
                let a = min(n - 1, max(0, Int(low * Double(n)))), b = min(n - 1, max(a, Int(high * Double(n))))
                return a...b
            }
            for y in span(rect.minY, rect.maxY) {
                for x in span(rect.minX, rect.maxX) {
                    // Rounded off, so a floating shape doesn't cast a slab.
                    let dx = (Double(x) + 0.5 - rect.midX * Double(n)) / max(1, rect.width * Double(n) / 2)
                    let dy = (Double(y) + 0.5 - rect.midY * Double(n)) / max(1, rect.height * Double(n) / 2)
                    if dx * dx * dx * dx + dy * dy * dy * dy <= 1.3 { field[y * n + x] = max(field[y * n + x], weight) }
                }
            }
        }
        // Three box blurs look like a Gaussian.
        for radius in [6, 5, 5] {
            for vertical in [false, true] {
                var next = field
                for line in 0..<n {
                    func index(_ i: Int) -> Int { vertical ? i * n + line : line * n + i }
                    var sum = 0.0
                    for i in 0...radius { sum += field[index(i)] }
                    for i in 0..<n {
                        next[index(i)] = sum / Double(radius * 2 + 1)
                        if i + radius + 1 < n { sum += field[index(i + radius + 1)] }
                        if i - radius >= 0 { sum -= field[index(i - radius)] }
                    }
                }
                field = next
            }
        }
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        for y in 0..<n {
            for x in 0..<n {
                let dx = (Double(x) / Double(n - 1) - 0.5) * 2, dy = (Double(y) / Double(n - 1) - 0.5) * 2
                let ambient = max(0, 1 - (dx * dx + dy * dy) * 1.5) * 0.16
                let edge = min(1, max(0, (1 - max(abs(dx), abs(dy))) * 6))
                pixels[(y * n + x) * 4 + 3] = UInt8(min(0.46, field[y * n + x] * 0.46 + ambient) * edge * 255)
            }
        }
        return image(pixels, n, n)
    }

    private static func image(_ pixels: [UInt8], _ width: Int, _ height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
