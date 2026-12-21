// Focus peaking, the measuring part: which pixels lie on an edge that is in sharp focus.
// Pure Core Graphics and Accelerate (vImage), no app state, so dev/peaking-test.swift can test it on its own.
// Method: luminance, a slight blur (3x3 tent) against JPEG and sensor noise, then the Sobel gradient.
// A pixel is marked when two things hold:
// 1. Its gradient is above a threshold that follows the frame's own contrast (a share of its strongest edges), so a
//    sharp subject with little contrast still shows something, but never below a noise floor (a multiple of the
//    typical gradient, which in a flat area is the noise) or a small fixed minimum.
// 2. The edge is steep for its height: gradient / local range (7x7) is high. A sharp step gives about 3,
//    a step blurred by 1.5 pixels about 2. This is what tells sharp from slightly soft, whatever the contrast.
import CoreGraphics
import Accelerate

enum PeakLevel: String, CaseIterable, Identifiable {
    case low = "Lav", medium = "Mellem", high = "Høj"
    var id: String { rawValue }
    /// Share of the strongest edges (99.5 percentile), multiple of the typical gradient, fixed minimum,
    /// and the least steepness (gradient / local range, in hundredths).
    var factors: (strong: Double, noise: Double, minimum: Int, steep: Int) {
        switch self {
        case .low: return (0.30, 5, 40, 260)
        case .medium: return (0.20, 4, 28, 230)
        case .high: return (0.12, 3, 18, 200)
        }
    }
}

enum PeakColor: String, CaseIterable, Identifiable {
    case red = "Rød", yellow = "Gul", blue = "Blå", white = "Hvid"
    var id: String { rawValue }
    var rgb: (UInt8, UInt8, UInt8) {
        switch self {
        case .red: return (255, 30, 30)
        case .yellow: return (255, 230, 0)
        case .blue: return (40, 140, 255)
        case .white: return (255, 255, 255)
        }
    }
}

struct PeakResult {
    let image: CGImage      // the colour where the edges are sharp, clear elsewhere
    let marked: [Bool]      // per pixel, row by row from the top, for the tests
    let width: Int
    let height: Int
    let threshold: Int
}

enum PeakingCore {
    /// The picture measured at `width` pixels wide (at most its own width). Any thread.
    static func measure(_ cg: CGImage, width maxWidth: Int, level: PeakLevel, color: PeakColor) -> PeakResult? {
        let w = max(8, min(maxWidth, cg.width))
        let h = max(8, Int((Double(cg.height) * Double(w) / Double(cg.width)).rounded()))
        // Luminance: Core Graphics converts and scales in one step.
        var gray = [UInt8](repeating: 0, count: w * h)
        let drawn: Bool = gray.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = w < cg.width ? .high : .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        // Slight blur.
        var soft = [UInt8](repeating: 0, count: w * h)
        gray.withUnsafeMutableBytes { src in
            soft.withUnsafeMutableBytes { dst in
                var s = vImage_Buffer(data: src.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                var d = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                _ = vImageTentConvolve_Planar8(&s, &d, nil, 0, 0, 3, 3, 0, vImage_Flags(kvImageEdgeExtend))
            }
        }
        // Local range: 7x7 maximum and minimum (into the buffers no longer needed).
        var low = [UInt8](repeating: 0, count: w * h)
        var high = gray
        soft.withUnsafeMutableBytes { src in
            high.withUnsafeMutableBytes { hi in
                low.withUnsafeMutableBytes { lo in
                    var s = vImage_Buffer(data: src.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                    var a = vImage_Buffer(data: hi.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                    var b = vImage_Buffer(data: lo.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                    _ = vImageMax_Planar8(&s, &a, nil, 0, 0, 7, 7, vImage_Flags(kvImageEdgeExtend))
                    _ = vImageMin_Planar8(&s, &b, nil, 0, 0, 7, 7, vImage_Flags(kvImageEdgeExtend))
                }
            }
        }
        gray = []
        // Sobel, |gx| + |gy| (0 to 2040). The outermost pixels stay 0.
        var grad = [UInt16](repeating: 0, count: w * h)
        var histogram = [Int](repeating: 0, count: 2041)
        soft.withUnsafeBufferPointer { p in
            grad.withUnsafeMutableBufferPointer { g in
                for y in 1..<(h - 1) {
                    let r0 = (y - 1) * w, r1 = y * w, r2 = (y + 1) * w
                    for x in 1..<(w - 1) {
                        let a = Int(p[r0 + x - 1]), b = Int(p[r0 + x]), c = Int(p[r0 + x + 1])
                        let d = Int(p[r1 + x - 1]), f = Int(p[r1 + x + 1])
                        let gg = Int(p[r2 + x - 1]), hh = Int(p[r2 + x]), i = Int(p[r2 + x + 1])
                        let gx = (c + 2 * f + i) - (a + 2 * d + gg)
                        let gy = (gg + 2 * hh + i) - (a + 2 * b + c)
                        let m = abs(gx) + abs(gy)
                        g[r1 + x] = UInt16(m)
                        histogram[m] += 1
                    }
                }
            }
        }
        let inner = max(1, (w - 2) * (h - 2))
        func percentile(_ q: Double) -> Int {
            let target = Int(Double(inner) * q)
            var sum = 0
            for (v, n) in histogram.enumerated() { sum += n; if sum > target { return v } }
            return 2040
        }
        let f = level.factors
        let threshold = max(Int(Double(percentile(0.995)) * f.strong), Int(Double(percentile(0.5)) * f.noise), f.minimum)
        // The overlay: premultiplied RGBA, opaque colour on the marked pixels.
        let (r, g, b) = color.rgb
        let colour = UInt32(r) | UInt32(g) << 8 | UInt32(b) << 16 | 0xFF00_0000  // RGBA in memory order
        var pixels = [UInt32](repeating: 0, count: w * h)
        var marked = [Bool](repeating: false, count: w * h)
        let steep = f.steep
        grad.withUnsafeBufferPointer { g in
            high.withUnsafeBufferPointer { hi in
                low.withUnsafeBufferPointer { lo in
                    pixels.withUnsafeMutableBufferPointer { out in
                        marked.withUnsafeMutableBufferPointer { m in
                            for k in 0..<(w * h) {
                                let v = Int(g[k])
                                if v > threshold && v * 100 > steep * (Int(hi[k]) - Int(lo[k])) { out[k] = colour; m[k] = true }
                            }
                        }
                    }
                }
            }
        }
        let data = pixels.withUnsafeBytes { Data($0) } as CFData
        guard let provider = CGDataProvider(data: data),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return PeakResult(image: image, marked: marked, width: w, height: h, threshold: threshold)
    }
}
