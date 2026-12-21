// Focus peaking ("Fokus-peaking"): edges in sharp focus are coloured over the large picture, live view and photos.
// Display only: a layer in the zoomed picture (ZoomView.swift), never in a file, an export, a copy with look or the
// client window. It follows zoom, pan and rotation, lies above the ghost overlay and under the grid and crop frames.
// The measure itself is in PeakingCore.swift. It runs off the main thread: live view drops peaking pictures rather
// than wait for them, and a photo is measured once per picture and zoom level, at the size it has on screen
// (at 100 % that is every pixel of the file).
import SwiftUI
import AppKit
import Combine

final class Peaking: ObservableObject {
    static let shared = Peaking()

    @Published var on: Bool { didSet { prefs.set(on, forKey: "peakingOn") } }
    @Published var color: PeakColor { didSet { prefs.set(color.rawValue, forKey: "peakingColor") } }
    @Published var level: PeakLevel { didSet { prefs.set(level.rawValue, forKey: "peakingLevel") } }

    private init() {
        on = prefs.bool(forKey: "peakingOn")
        color = PeakColor(rawValue: prefs.string(forKey: "peakingColor") ?? "") ?? .red
        level = PeakLevel(rawValue: prefs.string(forKey: "peakingLevel") ?? "") ?? .medium
    }

    func toggle() { on.toggle() }
}

/// The peaking layer inside a zoomed picture's canvas. Main thread, except the measuring.
final class PeakLayer {
    let layer = CALayer()
    /// The picture as shown (with look, turned like live view) that the overlay is made from.
    private(set) var source: CGImage?
    private var live = false
    private var width = 0
    private var shownFor: (image: CGImage, width: Int, settings: String)?
    private var busy = false
    private var again = false
    private var waiting: DispatchWorkItem?
    private var changes: AnyCancellable?
    private static let queue = DispatchQueue(label: "peaking", qos: .userInitiated)
    // For the self-test.
    private(set) var frames = 0    // live pictures put on screen
    private(set) var made = 0      // overlays measured
    private(set) var skipped = 0   // live pictures left out while one was being measured
    private(set) var last: PeakResult?

    init(in host: CALayer) {
        layer.name = "peaking"
        layer.actions = ["contents": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer.contentsGravity = .resize
        layer.magnificationFilter = .nearest  // crisp lines when zoomed past the measured size
        layer.zPosition = 10  // above the ghost overlay
        layer.frame = host.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.isHidden = true
        host.addSublayer(layer)
        // The value is published just before it changes, so look one turn later.
        changes = Peaking.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }
    }

    func remove() {
        changes = nil
        waiting?.cancel()
        source = nil
        layer.removeFromSuperlayer()
    }

    func place(_ frame: CGRect) {
        guard layer.frame != frame else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.frame = frame
        CATransaction.commit()
    }

    /// A new picture on screen, or a new zoom level (`width`: pixels to measure at).
    func show(_ cg: CGImage?, live newLive: Bool, width newWidth: Int) {
        if newLive, cg !== source { frames += 1 }
        if !newLive, cg !== source { set(nil) }  // never the last picture's edges over the next one
        source = cg
        live = newLive
        width = newWidth
        refresh()
    }

    private var settings: String { Peaking.shared.color.rawValue + Peaking.shared.level.rawValue }

    private func refresh() {
        guard Peaking.shared.on, let src = source, width > 0 else {
            waiting?.cancel()
            set(nil)
            return
        }
        if let s = shownFor, s.image === src, s.settings == settings, abs(s.width - width) * 10 <= s.width {
            return
        }
        if busy {
            again = true
            if live { skipped += 1 }
            return
        }
        waiting?.cancel()
        if live { start(); return }
        // A photo: wait until the zoom has settled.
        let job = DispatchWorkItem { [weak self] in self?.start() }
        waiting = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: job)
    }

    private func start() {
        waiting = nil
        guard Peaking.shared.on, let src = source, !busy else { return }
        busy = true
        let w = width, level = Peaking.shared.level, color = Peaking.shared.color, key = settings, isLive = live
        Self.queue.async { [weak self] in
            let r = PeakingCore.measure(src, width: w, level: level, color: color)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.made += 1
                // Live view: the overlay may be one picture behind. A photo: only for the picture still shown.
                if Peaking.shared.on, let r, isLive || src === self.source {
                    self.last = r
                    self.shownFor = (src, w, key)
                    self.set(r.image)
                }
                if self.again { self.again = false; self.refresh() }
            }
        }
    }

    private func set(_ image: CGImage?) {
        if image == nil { shownFor = nil }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if (layer.contents as AnyObject?) !== image { layer.contents = image }
        layer.isHidden = image == nil
        CATransaction.commit()
    }

    /// The picture with the overlay on top, drawn with Core Graphics as on screen; `part` is a share of the picture
    /// (0 to 1, from the top left). For the self-test.
    func composite(part: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> CGImage? {
        guard let any = layer.superlayer?.contents, CFGetTypeID(any as CFTypeRef) == CGImage.typeID else { return nil }
        let base = any as! CGImage  // type checked just above
        let W = CGFloat(base.width), H = CGFloat(base.height)
        let r = CGRect(x: part.minX * W, y: part.minY * H, width: part.width * W, height: part.height * H).integral
            .intersection(CGRect(x: 0, y: 0, width: W, height: H))
        guard r.width > 0, r.height > 0, let ctx = CGContext(data: nil, width: Int(r.width), height: Int(r.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Whole picture placed so that the part lands in the context (y up in Core Graphics).
        let all = CGRect(x: -r.minX, y: r.maxY - H, width: W, height: H)
        ctx.draw(base, in: all)
        if !layer.isHidden, let any = layer.contents, CFGetTypeID(any as CFTypeRef) == CGImage.typeID {
            ctx.interpolationQuality = .none
            ctx.draw(any as! CGImage, in: all)  // type checked just above
        }
        return ctx.makeImage()
    }
}

// MARK: - Controls

/// Items for the "Visning" menu.
struct PeakMenu: View {
    @ObservedObject var peaking = Peaking.shared

    var body: some View {
        Toggle("Fokus-peaking (P)", isOn: $peaking.on)
        Picker("Peaking-farve", selection: $peaking.color) {
            ForEach(PeakColor.allCases) { Text($0.rawValue).tag($0) }
        }
        Picker("Peaking-følsomhed", selection: $peaking.level) {
            ForEach(PeakLevel.allCases) { Text($0.rawValue).tag($0) }
        }
    }
}

/// The P key, hidden.
struct PeakKey: View {
    var body: some View {
        Button("") { Peaking.shared.toggle() }.keyboardShortcut("p", modifiers: []).opacity(0).accessibilityHidden(true)
    }
}

/// Short hint while peaking is on.
struct PeakHint: View {
    @ObservedObject var peaking = Peaking.shared

    var body: some View {
        if peaking.on {
            HStack(spacing: 6) {
                Circle().fill(swatch).frame(width: 8, height: 8)
                Text("Peaking viser skarpe kanter. Tjek altid billedet ved 100 %.")
                Button { peaking.on = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Slå fokus-peaking fra (P)")
            }
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(Color.black.opacity(0.6)))
            .environment(\.colorScheme, .dark)
            .padding(10)
        }
    }

    private var swatch: Color {
        let (r, g, b) = peaking.color.rgb
        return Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
    }
}
