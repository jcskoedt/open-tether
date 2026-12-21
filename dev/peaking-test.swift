// Tests the focus peaking measure (PeakingCore.swift) on drawn frames, without the app.
// A frame: the upper part has the same pattern twice, sharp on the left and blurred on the right; the lower part is
// flat grey with noise. Run through a JPEG round trip, as live view arrives.
// Build and run: xcrun swiftc -O -parse-as-library PeakingCore.swift dev/peaking-test.swift -o peaking-test && ./peaking-test
// ./peaking-test --write <file.jpg> draws a large 6000x4000 version for the app test (A7TETHER_SELFTEST=peaking).
import Foundation
import CoreGraphics
import ImageIO
import Accelerate

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "PASS " : "FAIL ") + what)
    if !ok { failures += 1 }
}

/// Grey values row by row; `low` and `high` are the pattern's two tones, `sigma` the noise.
func frame(width w: Int, height h: Int, low: Int, high: Int, sigma: Double, blur: Int? = nil, seed: UInt64 = 7) -> [UInt8] {
    var rng = seed
    func noise() -> Double {  // Box-Muller with a small LCG, the same every run
        func u() -> Double { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return Double(rng >> 11) / Double(1 << 53) + 1e-12 }
        return sqrt(-2 * log(u())) * cos(2 * .pi * u())
    }
    let top = h * 2 / 3, cell = max(8, w / 32)
    var pattern = [UInt8](repeating: 128, count: w * h)
    for y in 0..<top {
        for x in 0..<w {
            let lx = x % (w / 2)  // the same pattern in both halves
            var on = ((lx / cell) + (y / cell)) % 2 == 0
            if (lx / (cell / 2)) % 7 == 3 { on = (y / 3) % 2 == 0 }  // fine lines too
            pattern[y * w + x] = UInt8(on ? high : low)
        }
    }
    // Blur the right half of the pattern: three 1/40-of-width box passes, close to a Gaussian.
    let r = (blur ?? max(3, w / 80)) | 1
    var right = [UInt8](repeating: 0, count: (w / 2) * top)
    for y in 0..<top { for x in 0..<(w / 2) { right[y * (w / 2) + x] = pattern[y * w + w / 2 + x] } }
    var tmp = right
    right.withUnsafeMutableBytes { a in
        tmp.withUnsafeMutableBytes { b in
            var s = vImage_Buffer(data: a.baseAddress, height: vImagePixelCount(top), width: vImagePixelCount(w / 2), rowBytes: w / 2)
            var d = vImage_Buffer(data: b.baseAddress, height: vImagePixelCount(top), width: vImagePixelCount(w / 2), rowBytes: w / 2)
            for _ in 0..<3 {
                _ = vImageBoxConvolve_Planar8(&s, &d, nil, 0, 0, UInt32(r), UInt32(r), 0, vImage_Flags(kvImageEdgeExtend))
                swap(&s, &d)
            }
            if s.data != a.baseAddress { memcpy(a.baseAddress, s.data, a.count) }
        }
    }
    for y in 0..<top { for x in 0..<(w / 2) { pattern[y * w + w / 2 + x] = right[y * (w / 2) + x] } }
    // Noise everywhere: sensor noise; in the lower third that is all there is.
    for k in 0..<(w * h) { pattern[k] = UInt8(min(max(Double(pattern[k]) + noise() * sigma, 0), 255)) }
    return pattern
}

func image(_ g: [UInt8], _ w: Int, _ h: Int) -> CGImage {
    var rgba = [UInt8](repeating: 255, count: w * h * 4)
    for k in 0..<(w * h) { rgba[4 * k] = g[k]; rgba[4 * k + 1] = g[k]; rgba[4 * k + 2] = g[k] }
    let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    return ctx.makeImage()!
}

func jpeg(_ cg: CGImage, quality: Double = 0.8) -> Data {
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    CGImageDestinationFinalize(dest)
    return out as Data
}

func decode(_ d: Data) -> CGImage {
    let src = CGImageSourceCreateWithData(d as CFData, nil)!
    return CGImageSourceCreateImageAtIndex(src, 0, nil)!
}

/// Shares of marked pixels in the sharp half, the blurred half and the noisy flat area (borders between them left out).
func shares(_ r: PeakResult) -> (sharp: Double, blurred: Double, flat: Double) {
    let w = r.width, h = r.height, top = h * 2 / 3, m = max(6, w / 60)
    func share(_ xs: Range<Int>, _ ys: Range<Int>) -> Double {
        var n = 0, all = 0
        for y in ys { for x in xs { all += 1; if r.marked[y * w + x] { n += 1 } } }
        return Double(n) / Double(max(all, 1))
    }
    return (share(m..<(w / 2 - m), m..<(top - m)), share((w / 2 + m)..<(w - m), m..<(top - m)), share(m..<(w - m), (top + m)..<(h - m)))
}

@main
struct PeakingTest {
    static func main() {
        let args = CommandLine.arguments
        if args.count == 3, args[1] == "--write" {
            let big = decode(jpeg(image(frame(width: 6000, height: 4000, low: 50, high: 200, sigma: 3), 6000, 4000), quality: 0.92))
            try! jpeg(big, quality: 0.92).write(to: URL(fileURLWithPath: args[2]))
            print("wrote \(args[2])")
            return
        }
        let w = 1024, h = 683
        let cases: [(String, CGImage)] = [
            ("normal contrast", decode(jpeg(image(frame(width: w, height: h, low: 50, high: 200, sigma: 4), w, h)))),
            ("low contrast", decode(jpeg(image(frame(width: w, height: h, low: 115, high: 140, sigma: 2), w, h)))),
            ("slightly out of focus", decode(jpeg(image(frame(width: w, height: h, low: 50, high: 200, sigma: 4, blur: 3), w, h)))),
        ]
        for (name, cg) in cases {
            for level in PeakLevel.allCases {
                guard let r = PeakingCore.measure(cg, width: w, level: level, color: .red) else { check(false, "\(name) \(level.rawValue): measured"); continue }
                let s = shares(r)
                let text = String(format: "sharp %.2f %%, blurred %.2f %%, noisy flat %.3f %%, threshold %d", s.sharp * 100, s.blurred * 100, s.flat * 100, r.threshold)
                let slight = name.hasPrefix("slightly")
                if slight && level == .high { print("INFO \(name) Høj: \(text)"); continue }
                check(s.sharp > 0.01 && s.sharp > (slight ? 2 : 4) * s.blurred, "\(name) \(level.rawValue): sharp half clearly more than blurred (\(text))")
                check(s.flat < 0.002, "\(name) \(level.rawValue): almost nothing in the noisy flat area")
            }
        }
        // Higher sensitivity marks more.
        let cg = cases[0].1
        let n = PeakLevel.allCases.map { l in PeakingCore.measure(cg, width: w, level: l, color: .red)!.marked.filter { $0 }.count }
        check(n[0] <= n[1] && n[1] <= n[2], "Lav <= Mellem <= Høj (\(n))")
        // The colour is used, and the rest is clear.
        let r = PeakingCore.measure(cg, width: w, level: .medium, color: .yellow)!
        let px = r.image.dataProvider!.data! as Data
        let k = r.marked.firstIndex(of: true)!, z = r.marked.firstIndex(of: false)!
        check(px[4 * k] == 255 && px[4 * k + 1] == 230 && px[4 * k + 2] == 0 && px[4 * k + 3] == 255 && px[4 * z + 3] == 0, "yellow on edges, clear elsewhere")
        // Smaller than the picture when asked.
        check(PeakingCore.measure(cg, width: 512, level: .medium, color: .red)?.width == 512, "measured at half size")
        // Speed: a live view frame, and a 24 megapixel picture.
        var t = Date()
        for _ in 0..<20 { _ = PeakingCore.measure(cg, width: w, level: .medium, color: .red) }
        let live = Date().timeIntervalSince(t) / 20 * 1000
        check(live < 20, String(format: "live view frame (1024 px) in %.1f ms", live))
        let big = image(frame(width: 6000, height: 4000, low: 50, high: 200, sigma: 3), 6000, 4000)
        t = Date()
        let rb = PeakingCore.measure(big, width: 6000, level: .medium, color: .red)
        let ms = Date().timeIntervalSince(t) * 1000
        check(rb != nil && ms < 2000, String(format: "24 megapixel picture in %.0f ms", ms))
        if let rb { let s = shares(rb); check(s.sharp > 4 * s.blurred && s.flat < 0.002, String(format: "24 MP: sharp %.2f %%, blurred %.2f %%, flat %.3f %%", s.sharp * 100, s.blurred * 100, s.flat * 100)) }
        print("peaking-test: \(failures) failures")
        exit(Int32(failures))
    }
}
