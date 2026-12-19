// Draws the two test pictures the fake cameras send (dev/frames/1.jpg and 2.jpg), 1024 x 683.
// Only gradients, colour bars and plain patches, so the repo owns every pixel.
// Run:  xcrun swift dev/make-frames.swift dev/frames
import CoreGraphics
import Foundation
import ImageIO

let w = 1024, h = 683
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let dir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "frames"
try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

func color(_ r: Double, _ g: Double, _ b: Double) -> CGColor { CGColor(colorSpace: space, components: [r, g, b, 1])! }
func gradient(_ ctx: CGContext, _ a: CGColor, _ b: CGColor, from: CGPoint, to: CGPoint, in rect: CGRect) {
    ctx.saveGState()
    ctx.clip(to: rect)
    let g = CGGradient(colorsSpace: space, colors: [a, b] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}
func save(_ name: String, _ draw: (CGContext) -> Void) {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    draw(ctx)
    let url = URL(fileURLWithPath: dir).appendingPathComponent(name) as CFURL
    let out = CGImageDestinationCreateWithURL(url, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(out, ctx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    if !CGImageDestinationFinalize(out) { print("Could not write \(name)"); exit(1) }
    print("Wrote \(dir)/\(name)")
}

// 1: colour bars, a grey ramp and skin-like patches.
save("1.jpg") { ctx in
    let bars: [(Double, Double, Double)] = [(0.75, 0.75, 0.75), (0.75, 0.75, 0), (0, 0.75, 0.75), (0, 0.75, 0), (0.75, 0, 0.75), (0.75, 0, 0), (0, 0, 0.75)]
    let bw = CGFloat(w) / CGFloat(bars.count)
    for (i, c) in bars.enumerated() {
        ctx.setFillColor(color(c.0, c.1, c.2))
        ctx.fill(CGRect(x: CGFloat(i) * bw, y: 283, width: bw + 1, height: 400))
    }
    gradient(ctx, color(0, 0, 0), color(1, 1, 1), from: CGPoint(x: 0, y: 0), to: CGPoint(x: w, y: 0), in: CGRect(x: 0, y: 183, width: w, height: 100))
    let skin: [(Double, Double, Double)] = [(0.96, 0.80, 0.69), (0.88, 0.67, 0.53), (0.76, 0.54, 0.40), (0.60, 0.40, 0.28), (0.42, 0.27, 0.19), (0.27, 0.17, 0.12)]
    let sw = CGFloat(w) / CGFloat(skin.count)
    for (i, c) in skin.enumerated() {
        ctx.setFillColor(color(c.0, c.1, c.2))
        ctx.fill(CGRect(x: CGFloat(i) * sw, y: 0, width: sw + 1, height: 183))
    }
}

// 2: a sky-like gradient, a green field and round patches in strong colours.
save("2.jpg") { ctx in
    gradient(ctx, color(0.20, 0.45, 0.85), color(0.85, 0.92, 1.0), from: CGPoint(x: 0, y: h), to: CGPoint(x: 0, y: 260), in: CGRect(x: 0, y: 260, width: w, height: h - 260))
    gradient(ctx, color(0.15, 0.35, 0.12), color(0.55, 0.70, 0.30), from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 260), in: CGRect(x: 0, y: 0, width: w, height: 260))
    let dots: [(Double, Double, Double)] = [(0.95, 0.30, 0.20), (1.0, 0.80, 0.10), (0.90, 0.90, 0.88), (0.10, 0.10, 0.12), (0.55, 0.25, 0.70)]
    for (i, c) in dots.enumerated() {
        ctx.setFillColor(color(c.0, c.1, c.2))
        ctx.fillEllipse(in: CGRect(x: 80 + CGFloat(i) * 180, y: 300 + CGFloat(i % 2) * 120, width: 150, height: 150))
    }
}
