// Ghost overlay ("Spøgelsesbillede"): a faint copy of a picture over the large live view, so the next product
// can be placed exactly like the last one. Display only: never saved to a file, never in exports or other windows.
// The ghost is a layer inside the zoomed live picture (ZoomView.swift), so it follows zoom, pan and rotation,
// and SwiftUI draws the grid and crop frames above it.
import SwiftUI
import AppKit
import Combine
import CoreImage
import ImageIO

final class Ghost: ObservableObject {
    static let shared = Ghost()
    enum Source: String { case latest, pinned }
    static let opacityRange = 0.1...0.8

    @Published var on: Bool { didSet { prefs.set(on, forKey: "ghostOn"); if on { resolve() } } }
    @Published var source: Source { didSet { prefs.set(source.rawValue, forKey: "ghostSource"); resolve() } }
    /// 10 to 80 %.
    @Published var opacity: Double {
        didSet {
            let c = min(max(opacity, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
            if c != opacity { opacity = c }
            prefs.set(opacity, forKey: "ghostOpacity")
        }
    }
    /// Difference blend: what lines up turns black, what has moved lights up.
    @Published var difference: Bool { didSet { prefs.set(difference, forKey: "ghostDifference") } }
    /// The picture pinned with "Brug som reference", remembered by path.
    @Published private(set) var pinned: URL?
    /// The picture the ghost shows now, after any fallback.
    @Published private(set) var reference: URL?
    /// Short note when the pinned picture can't be used.
    @Published private(set) var note: String?
    /// The reference, loaded once off the main thread, as stored on the sensor (like live view before it is turned).
    @Published private(set) var picture: CGImage?
    private var storeChanges: AnyCancellable?
    private var loads = 0

    private init() {
        on = prefs.bool(forKey: "ghostOn")
        source = Source(rawValue: prefs.string(forKey: "ghostSource") ?? "") ?? .latest
        let o = prefs.object(forKey: "ghostOpacity") as? Double ?? 0.35
        opacity = min(max(o, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
        difference = prefs.bool(forKey: "ghostDifference")
        pinned = prefs.string(forKey: "ghostPinned").map { URL(fileURLWithPath: $0) }
    }

    func toggle() { on.toggle() }

    /// "Brug som reference": pins the picture and shows it.
    func pin(_ url: URL) {
        pinned = url
        prefs.set(url.path, forKey: "ghostPinned")
        if source != .pinned { source = .pinned } else { resolve() }
        if !on { on = true }
    }

    /// Picks the picture to show: the pinned one if it is still there, else the newest. Main thread.
    func resolve() {
        if storeChanges == nil {
            // New pictures and deleted files: "Seneste billede" follows, a vanished reference falls back.
            storeChanges = PhotoStore.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
                if self?.on == true { self?.resolve() }
            }
        }
        var url: URL?
        var why: String?
        if source == .pinned {
            if let p = pinned, FileManager.default.fileExists(atPath: p.path) { url = p }
            else { why = pinned == nil ? "Ingen reference valgt. Viser seneste billede." : "Referencen findes ikke mere. Viser seneste billede." }
        }
        if url == nil { url = Camera.shared.shots.first?.display }
        if note != why { note = why }
        guard url != reference || (picture == nil && url != nil) else { return }
        reference = url
        load(url)
    }

    private func load(_ url: URL?) {
        loads += 1
        let n = loads
        guard let url else { picture = nil; return }
        DispatchQueue.global(qos: .userInitiated).async {
            let cg = Self.read(url)
            DispatchQueue.main.async {
                guard n == self.loads else { return }
                self.picture = cg
            }
        }
    }

    /// No EXIF turn: live view comes from the sensor the same way, and is turned by the live view rotation.
    /// A downscaled decode: the preview inside the file when it is large enough (a RAW file's), so a RAW file is
    /// not developed in full for every new picture. Else (a JPEG's tiny EXIF preview) the picture, decoded small.
    static func read(_ url: URL, maxPixels: Int = 1600) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        func thumb(always: Bool) -> CGImage? {
            let opts: [CFString: Any] = [
                always ? kCGImageSourceCreateThumbnailFromImageAlways : kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        }
        if let embedded = thumb(always: false), max(embedded.width, embedded.height) >= min(maxPixels, 1000) { return embedded }
        return thumb(always: true)
    }

    /// The reference turned like live view and fitted to the live picture's pixel size. Off the main thread, once per size.
    static func fit(_ cg: CGImage, rotation: Int, to size: CGSize) -> CGImage? {
        let w = Int(size.width.rounded()), h = Int(size.height.rounded())
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        let sideways = rotation == 90 || rotation == 270
        let shown = sideways ? CGSize(width: cg.height, height: cg.width) : CGSize(width: cg.width, height: cg.height)
        let r = fittedRect(shown, in: CGSize(width: w, height: h))
        ctx.translateBy(x: r.midX, y: r.midY)
        ctx.rotate(by: -CGFloat(rotation) * .pi / 180)  // clockwise on screen, as NSImage.turned
        let dw = sideways ? r.height : r.width, dh = sideways ? r.width : r.height
        ctx.draw(cg, in: CGRect(x: -dw / 2, y: -dh / 2, width: dw, height: dh))
        return ctx.makeImage()
    }
}

/// The ghost layer inside the live picture's canvas. Made only for the large live view on the camera page.
final class GhostLayer {
    /// For the self-test.
    static weak var current: GhostLayer?
    let layer = CALayer()
    private(set) var fitted: CGImage?
    private var size = CGSize.zero
    private var rotation = -1
    private var fittedFrom: CGImage?
    private var jobs = 0
    private var changes: AnyCancellable?

    init(in host: CALayer) {
        layer.actions = ["contents": NSNull(), "opacity": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer.contentsGravity = .resize
        layer.frame = host.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.isHidden = true
        host.addSublayer(layer)
        // The value is published just before it changes, so look one turn later.
        changes = Ghost.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.apply() }
        Self.current = self
        if Ghost.shared.on { Ghost.shared.resolve() }
        apply()
    }

    func remove() {
        changes = nil
        layer.removeFromSuperlayer()
    }

    /// Called with every live picture; does nothing unless the size or rotation changed.
    func update(pixels: CGSize, rotation newRotation: Int, frame: CGRect) {
        if layer.frame != frame {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.frame = frame
            CATransaction.commit()
        }
        guard pixels != size || newRotation != rotation else { return }
        size = pixels
        rotation = newRotation
        fittedFrom = nil
        fitted = nil  // the old fit would show stretched to the new shape until the new one is ready
        apply()
    }

    /// The live picture with the ghost on top, drawn with Core Graphics the way the layers blend on screen.
    /// For the self-test: window pictures leave out Core Image filters such as the difference blend.
    func composite() -> CGImage? {
        guard let any = layer.superlayer?.contents, CFGetTypeID(any as CFTypeRef) == CGImage.typeID else { return nil }
        let base = any as! CGImage  // type checked just above
        let g = Ghost.shared
        guard let ctx = CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let all = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        ctx.draw(base, in: all)
        if let fitted, !layer.isHidden {
            ctx.setAlpha(CGFloat(layer.opacity))
            ctx.setBlendMode(g.difference ? .difference : .normal)
            ctx.draw(fitted, in: all)
        }
        return ctx.makeImage()
    }

    private func apply() {
        let g = Ghost.shared
        if g.on, let pic = g.picture, pic !== fittedFrom, size.width > 0 {
            fittedFrom = pic
            jobs += 1
            let n = jobs, size = size, rotation = rotation
            DispatchQueue.global(qos: .userInitiated).async {
                let img = Ghost.fit(pic, rotation: rotation, to: size)
                DispatchQueue.main.async {
                    guard n == self.jobs else { return }
                    self.fitted = img
                    self.apply()
                }
            }
        }
        if g.picture == nil { fitted = nil; fittedFrom = nil }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if (layer.contents as AnyObject?) !== fitted { layer.contents = fitted }
        layer.isHidden = !g.on || fitted == nil
        layer.opacity = g.difference ? 1 : Float(g.opacity)
        layer.compositingFilter = g.difference ? CIFilter(name: "CIDifferenceBlendMode") : nil
        CATransaction.commit()
    }
}

// MARK: - Controls

/// Small bar over the live view while the ghost is on.
struct GhostControls: View {
    @ObservedObject var ghost = Ghost.shared

    var body: some View {
        if ghost.on {
            HStack(spacing: 6) {
                Image(systemName: "square.on.square.dashed").help("Spøgelsesbillede (G)")
                Slider(value: $ghost.opacity, in: Ghost.opacityRange).frame(width: 90).controlSize(.mini)
                    .disabled(ghost.difference).help("Hvor tydeligt spøgelsesbilledet er")
                Text("\(Int((ghost.opacity * 100).rounded())) %").monospacedDigit().frame(width: 34, alignment: .trailing)
                    .opacity(ghost.difference ? 0.4 : 1)
                Toggle("Forskel", isOn: $ghost.difference).toggleStyle(.button).controlSize(.small)
                    .help("Det, der står ens, bliver sort. Det, der har flyttet sig, lyser op.")
                if let n = ghost.note ?? (ghost.reference == nil ? "Intet billede endnu" : nil) {
                    Text(n).foregroundColor(.orange).lineLimit(1)
                }
                Button { ghost.on = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Slå spøgelsesbilledet fra (G)")
            }
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(Color.black.opacity(0.6)))
            .environment(\.colorScheme, .dark)
            .padding(10)
        }
    }
}

/// Items for the "Visning" menu.
struct GhostMenu: View {
    @ObservedObject var ghost = Ghost.shared

    var body: some View {
        Toggle("Spøgelsesbillede (G)", isOn: $ghost.on)
        Picker("Spøgelsesbillede fra", selection: $ghost.source) {
            Text("Seneste billede").tag(Ghost.Source.latest)
            Text(ghost.pinned.map { "Fast reference: " + $0.deletingPathExtension().lastPathComponent } ?? "Fast reference")
                .tag(Ghost.Source.pinned)
        }
        .pickerStyle(.inline)
    }
}

/// The G key, hidden.
struct GhostKey: View {
    var body: some View {
        Button("") { Ghost.shared.toggle() }.keyboardShortcut("g", modifiers: []).opacity(0).accessibilityHidden(true)
    }
}

/// "Brug som reference" for the large picture.
struct GhostPinButton: View {
    let url: URL
    @ObservedObject private var ghost = Ghost.shared

    init(url: URL) { self.url = url }

    var body: some View {
        let pinned = ghost.source == .pinned && ghost.pinned == url
        Button { ghost.pin(url) } label: {
            Label(pinned ? "Reference" : "Brug som reference", systemImage: pinned ? "pin.fill" : "pin")
        }
        .help("Vis billedet som spøgelsesbillede over live view")
    }
}

// MARK: - Self-test (A7TETHER_SELFTEST=ghost, needs two pictures in today's folder)

enum GhostSelfTest {
    static func run(_ cam: Camera, check: (Bool, String) -> Void, wait: (Double, () -> Bool) -> Bool, picture: (String) -> Void) {
        func onMain<T>(_ f: () -> T) -> T { DispatchQueue.main.sync(execute: f) }
        let g = Ghost.shared
        let root = env["A7TETHER_ROOT"] ?? "/"
        func save(_ suffix: String) {
            guard let path = env["A7TETHER_SNAPSHOT"]?.replacingOccurrences(of: ".png", with: suffix) else { return }
            picture(path.replacingOccurrences(of: ".png", with: "-window.png"))
            let ok = GhostLayer.current?.composite().flatMap { cg -> Bool? in
                let rep = NSBitmapImageRep(cgImage: cg)
                return (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))) != nil
            } ?? false
            check(ok, "ghost: picture saved to \(path)")
        }
        func files() -> Int {
            (FileManager.default.enumerator(atPath: root)?.allObjects.count) ?? -1
        }
        let before = files()
        check(wait(20) { cam.frame != nil && GhostLayer.current != nil }, "ghost: live view with a ghost layer")
        check(onMain { !g.on && g.source == .latest && abs(g.opacity - 0.35) < 0.001 && !g.difference }, "ghost: off, newest picture, 35 % by default")
        check(onMain { GhostLayer.current?.layer.isHidden == true }, "ghost: hidden while off")
        check(wait(20) { cam.shots.count >= 2 }, "ghost: two pictures to use")
        let shots = onMain { cam.shots.map(\.display) }
        guard shots.count >= 2 else { return }
        onMain { g.toggle() }  // what G does
        check(wait(10) { g.on && g.reference == shots[0] && GhostLayer.current?.fitted != nil && GhostLayer.current?.layer.isHidden == false },
              "ghost: G turns it on with the newest picture (\(onMain { g.reference?.lastPathComponent ?? "-" }))")
        let liveSize = onMain { cam.frame.map { CGSize(width: $0.size.width, height: $0.size.height) } ?? .zero }
        let ghostSize = onMain { GhostLayer.current?.fitted.map { CGSize(width: $0.width, height: $0.height) } ?? .zero }
        check(ghostSize == liveSize, "ghost: made once at live view size (\(Int(ghostSize.width))x\(Int(ghostSize.height)), live \(Int(liveSize.width))x\(Int(liveSize.height)))")
        check(onMain { abs((GhostLayer.current?.layer.opacity ?? 0) - 0.35) < 0.001 && GhostLayer.current?.layer.compositingFilter == nil }, "ghost: normal blend at 35 %")
        let n = onMain { cam.framesShown }
        check(wait(15) { cam.framesShown > n + 3 }, "ghost: live view keeps running")
        usleep(800_000)
        onMain { save("-normal.png") }
        onMain { g.difference = true }
        check(wait(5) { GhostLayer.current?.layer.compositingFilter != nil && GhostLayer.current?.layer.opacity == 1 }, "ghost: Forskel uses difference blend")
        usleep(800_000)
        onMain { save("-forskel.png") }
        onMain { g.difference = false; g.opacity = 0.95 }
        check(onMain { abs(g.opacity - 0.8) < 0.001 }, "ghost: at most 80 %")
        onMain { g.opacity = 0.01 }
        check(onMain { abs(g.opacity - 0.1) < 0.001 }, "ghost: at least 10 %")
        onMain { g.opacity = 0.35 }
        // Pin the older picture.
        onMain { g.pin(shots[1]) }
        check(wait(10) { g.source == .pinned && g.reference == shots[1] && g.picture != nil }, "ghost: pinned picture shown")
        check(onMain { prefs.string(forKey: "ghostPinned") == shots[1].path && prefs.string(forKey: "ghostSource") == "pinned" }, "ghost: pinned path remembered")
        onMain { g.source = .latest }
        check(wait(10) { g.reference == shots[0] }, "ghost: back to the newest picture")
        onMain { g.source = .pinned }
        check(wait(10) { g.reference == shots[1] }, "ghost: and to the pinned one again")
        // A pinned file that disappears falls back to the newest picture.
        let gone = URL(fileURLWithPath: root).deletingLastPathComponent().appendingPathComponent("ghost-ref.jpg")
        try? FileManager.default.removeItem(at: gone)
        try? FileManager.default.copyItem(at: shots[1], to: gone)
        onMain { g.pin(gone) }
        check(wait(10) { g.reference == gone && g.note == nil }, "ghost: pinned a file outside the folder")
        try? FileManager.default.removeItem(at: gone)
        onMain { g.resolve() }
        check(wait(10) { g.reference == shots[0] && g.note != nil && GhostLayer.current?.fitted != nil },
              "ghost: missing reference falls back (\(onMain { g.note ?? "-" }))")
        // Follows the live view rotation.
        onMain { prefs.set(90, forKey: "rotation") }
        check(wait(10) {
            guard let f = cam.frame, let gh = GhostLayer.current?.fitted else { return false }
            return gh.width == Int(f.size.height) && gh.height == Int(f.size.width)
        }, "ghost: turns with live view")
        onMain { prefs.set(0, forKey: "rotation") }
        onMain { g.toggle() }
        check(wait(5) { !g.on && GhostLayer.current?.layer.isHidden == true }, "ghost: G turns it off")
        check(files() == before, "ghost: no files written (\(before) -> \(files()))")
    }
}
