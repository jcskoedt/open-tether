// Large picture with zoom: pinch, double-click, Cmd + scroll wheel, or the keys Z, + and -.
// Built on NSScrollView, so panning and pinching feel like in Preview.
import SwiftUI
import AppKit
import Combine
import ImageIO

/// Where the user has zoomed to. Shared, so the same spot stays in view when the next picture is shown.
final class Zoom: ObservableObject {
    static let shared = Zoom()
    /// 1 = the whole picture fits the window.
    @Published fileprivate(set) var scale: CGFloat = 1
    /// Percent of the file's real pixels (100 = one picture pixel per screen pixel).
    @Published fileprivate(set) var percent = 0
    /// The file on screen; nil for live view and pictures still on their way.
    @Published fileprivate(set) var file: URL?
    /// The zoom and spot the view must keep. Set at once (main thread); `scale` and `percent` follow one turn later,
    /// because they may change while SwiftUI is updating. A layout in between must restore this, not the old `scale`.
    fileprivate var wanted: CGFloat = 1
    fileprivate var center = CGPoint(x: 0.5, y: 0.5)
    fileprivate(set) weak var view: ZoomScrollView?

    var zoomed: Bool { scale > 1.01 }

    func reset() {
        center = CGPoint(x: 0.5, y: 0.5)
        wanted = 1
        if scale != 1 { scale = 1 }
        view?.restore()
    }
    /// Between the whole picture and 100 %.
    func toggle() { view?.toggle(at: nil) }
    func step(_ factor: CGFloat) { view?.zoom(by: factor, at: nil) }

    fileprivate func attach(_ v: ZoomScrollView) { view = v }
    fileprivate func set(_ newScale: CGFloat, _ newPercent: Int) {
        if abs(scale - newScale) > 0.001 { scale = newScale }
        if percent != newPercent { percent = newPercent }
    }
}

struct ZoomStage: View {
    let image: NSImage
    /// The file behind the picture. All its pixels are read when the user zooms in. Nil while it is on its way.
    let url: URL?
    var grid = false
    var crop = CropGuide.off
    /// Live view has few pixels of its own, so it is measured in times enlarged instead of percent.
    var live = false
    /// The live view rotation when the ghost overlay may show (GhostOverlay.swift); nil everywhere else.
    var ghost: Int?
    @ObservedObject private var zoom = Zoom.shared

    init(image: NSImage, url: URL?, live: Bool = false, grid: Bool = false, crop: CropGuide = .off, ghost: Int? = nil) {
        self.image = image
        self.url = url
        self.live = live
        self.grid = grid
        self.crop = crop
        self.ghost = ghost
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ZoomSurface(image: image, url: url, live: live, ghost: ghost)
            if !zoom.zoomed && (grid || crop != .off) {
                GeometryReader { geo in
                    Canvas { ctx, _ in drawGuides(&ctx, rect: fittedRect(image.size, in: geo.size), grid: grid, crop: crop) }
                }
                .allowsHitTesting(false)
            }
            // Above the grid and crop frames, so they never cover the text; the overlay itself is under them.
            PeakHint().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            HStack(spacing: 2) {
                LookBadge()
                Button { zoom.step(1 / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .keyboardShortcut("-", modifiers: []).disabled(!zoom.zoomed).help("Zoom ud (-)")
                Button { zoom.toggle() } label: {
                    Text(!zoom.zoomed ? "Zoom" : live ? String(format: "%.1f×", zoom.scale).replacingOccurrences(of: ".", with: ",") : "\(zoom.percent) %").monospacedDigit().frame(minWidth: 48)
                }
                .keyboardShortcut("z", modifiers: []).help("Skift mellem hele billedet og \(live ? "3×" : "100 %") (Z eller dobbeltklik)")
                Button { zoom.step(1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                    .keyboardShortcut("+", modifiers: []).help("Zoom ind (+)")
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.6)))
            .environment(\.colorScheme, .dark)
            .padding(10)
        }
        .background(PeakKey())
    }
}

private struct ZoomSurface: NSViewRepresentable {
    let image: NSImage
    let url: URL?
    let live: Bool
    let ghost: Int?

    func makeNSView(context: Context) -> ZoomScrollView { ZoomScrollView() }
    func updateNSView(_ view: ZoomScrollView, context: Context) { view.show(image, url: url, live: live); view.setGhost(ghost) }
    static func dismantleNSView(_ view: ZoomScrollView, coordinator: ()) { view.close() }
}

final class ZoomScrollView: NSScrollView {
    private let canvas = ZoomCanvas()
    private var shown: NSImage?
    private var url: URL?
    private var live = false
    private var pixels = CGSize.zero          // of the picture on screen
    private var filePixelWidth: CGFloat = 0   // of the whole file
    private var fullLoading = false
    private(set) var fullLoaded = false
    private var restoring = false
    private var observers: [NSObjectProtocol] = []
    private var original: CGImage?  // without look
    private var lookChanges: AnyCancellable?
    private var ghost: GhostLayer?
    private var ghostRotation = 0
    /// Focus peaking (FocusPeaking.swift), always there, hidden while off.
    private(set) var peak: PeakLayer!

    init() {
        super.init(frame: .zero)
        contentView = CenteringClipView()
        documentView = canvas
        drawsBackground = true
        backgroundColor = .black
        contentView.backgroundColor = .black
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        allowsMagnification = true
        minMagnification = 1
        maxMagnification = 8
        contentView.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: contentView, queue: nil) { [weak self] _ in self?.remember() })
        // The value is published just before it changes, so draw one turn later.
        lookChanges = Looks.shared.$version.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, let cg = self.original else { return }
            self.canvas.picture = self.withLook(cg)
        }
        canvas.onPicture = { [weak self] in self?.peakUpdate() }
        if let host = canvas.layer { peak = PeakLayer(in: host) }
        Zoom.shared.attach(self)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func close() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        lookChanges = nil
        setGhost(nil)
        peak?.remove()
        original = nil
        canvas.picture = nil
    }

    func show(_ image: NSImage, url newURL: URL?, live newLive: Bool) {
        Zoom.shared.attach(self)
        if live, newLive, shown != nil, image.size == shown?.size {
            // The next live view picture: only swap it, so a pinch or pan in progress is not disturbed.
            if shown !== image { shown = image; put(image) }
            return
        }
        live = newLive
        DispatchQueue.main.async { if Zoom.shared.view === self, Zoom.shared.file != newURL { Zoom.shared.file = newURL } }
        let sameFile = newURL != nil && newURL == url
        guard shown !== image || !sameFile else { return }
        shown = image
        if !sameFile {
            url = newURL
            filePixelWidth = 0
            fullLoaded = false
            fullLoading = false
        }
        if !(sameFile && fullLoaded) { put(image) }
        restore()
    }

    private func put(_ image: NSImage) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        pixels = CGSize(width: cg.width, height: cg.height)
        original = cg
        canvas.picture = withLook(cg)
        Looks.shared.offer(cg, live: live)
        ghost?.update(pixels: pixels, rotation: ghostRotation, frame: canvas.bounds)
    }

    /// The ghost overlay sits in the canvas, so it zooms and pans with the live picture.
    func setGhost(_ rotation: Int?) {
        guard let rotation, let host = canvas.layer else { ghost?.remove(); ghost = nil; return }
        if ghost == nil {
            canvas.layerUsesCoreImageFilters = true  // for the difference blend
            ghost = GhostLayer(in: host)
        }
        ghostRotation = rotation
        ghost?.update(pixels: pixels, rotation: rotation, frame: canvas.bounds)
    }

    /// A copy that was saved with a look must not get one on top.
    private func withLook(_ cg: CGImage) -> CGImage { PhotoStore.isLook(url) ? cg : Looks.shared.applied(to: cg) }

    override func layout() {
        super.layout()
        let old = canvas.frame.size
        fit()
        if canvas.frame.size != old { restore() }
    }

    private func fit() {
        let size = fittedRect(pixels, in: bounds.size).size
        if size.width > 0, canvas.frame.size != size {
            restoring = true
            canvas.setFrameSize(size)
            restoring = false
            ghost?.update(pixels: pixels, rotation: ghostRotation, frame: canvas.bounds)
            peak?.place(canvas.bounds)
        }
    }

    /// Peaking is measured on the picture as shown, at the size it has on screen (live view: its own size).
    private func peakUpdate() {
        guard let peak else { return }
        peak.place(canvas.bounds)
        guard let pic = canvas.picture else { peak.show(nil, live: live, width: 0); return }
        if live { peak.show(pic, live: true, width: pic.width); return }
        guard canvas.frame.width > 0 else { return }  // the first layout comes back here
        let onScreen = canvas.frame.width * magnification * (window?.backingScaleFactor ?? 2)
        peak.show(pic, live: false, width: Int(min(CGFloat(pic.width), onScreen).rounded()))
    }

    /// The part of the picture in view, as shares of it from the top left. For the self-test.
    func visiblePart() -> CGRect {
        let b = contentView.bounds, f = canvas.frame
        guard f.width > 0, f.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let r = b.intersection(CGRect(origin: .zero, size: f.size))
        return CGRect(x: r.minX / f.width, y: 1 - r.maxY / f.height, width: r.width / f.width, height: r.height / f.height)
    }

    /// Back to the remembered zoom and spot, also after a new picture or a new window size.
    func restore() {
        fit()
        guard canvas.frame.width > 0 else { return }
        restoring = true
        maxMagnification = max(8, actualSize * 4)
        let z = Zoom.shared
        magnification = z.wanted
        let c = CGPoint(x: z.center.x * canvas.frame.width, y: z.center.y * canvas.frame.height)
        let seen = contentView.bounds.size
        contentView.scroll(to: contentView.constrainBoundsRect(
            CGRect(x: c.x - seen.width / 2, y: c.y - seen.height / 2, width: seen.width, height: seen.height)).origin)
        reflectScrolledClipView(contentView)
        restoring = false
        remember()
    }

    /// The magnification where one picture pixel covers one screen pixel.
    private var actualSize: CGFloat {
        guard canvas.frame.width > 0 else { return 1 }
        if filePixelWidth == 0, let url { filePixelWidth = Self.width(of: url) }
        let width = max(filePixelWidth, pixels.width)
        return width / (canvas.frame.width * (window?.backingScaleFactor ?? 2))
    }

    private func remember() {
        guard !restoring, canvas.frame.width > 0 else { return }
        let b = contentView.bounds
        let c = magnification > 1.001
            ? CGPoint(x: min(max(b.midX / canvas.frame.width, 0), 1), y: min(max(b.midY / canvas.frame.height, 0), 1))
            : CGPoint(x: 0.5, y: 0.5)
        let scale = magnification, percent = Int((scale / actualSize * 100).rounded())
        if Zoom.shared.view === self {
            Zoom.shared.wanted = scale
            Zoom.shared.center = c
        }
        // May be called while SwiftUI is updating its views.
        DispatchQueue.main.async {
            guard Zoom.shared.view === self else { return }
            Zoom.shared.set(scale, percent)
        }
        if scale > 1.01 { loadAllPixels() }
        peakUpdate()
    }

    private func loadAllPixels() {
        guard let url, !fullLoaded, !fullLoading else { return }
        fullLoading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let full = Camera.loadImage(url, maxPixels: 20_000)
            DispatchQueue.main.async {
                guard let self, self.url == url else { return }
                self.fullLoading = false
                self.fullLoaded = true
                if let full { self.put(full); self.restore() }
            }
        }
    }

    func zoom(by factor: CGFloat, at point: NSPoint?) {
        let b = contentView.bounds
        let to = min(max(magnification * factor, minMagnification), maxMagnification)
        guard canvas.frame.width > 0 else {
            // Not laid out yet: keep the wish, the first layout restores it.
            Zoom.shared.wanted = to < 1.02 ? 1 : to
            DispatchQueue.main.async { Zoom.shared.set(Zoom.shared.wanted, 0) }
            return
        }
        setMagnification(to < 1.02 ? 1 : to, centeredAt: point ?? NSPoint(x: b.midX, y: b.midY))
        remember()
    }

    func toggle(at point: NSPoint?) {
        zoom(by: (magnification > 1.01 ? 1 : live ? 3 : max(actualSize, 1.5)) / magnification, at: point)
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else { super.scrollWheel(with: event); return }
        let steps = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 100 : event.scrollingDeltaY / 5
        zoom(by: exp(steps), at: canvas.convert(event.locationInWindow, from: nil))
    }

    private static func width(of url: URL) -> CGFloat {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? CGFloat, let h = p[kCGImagePropertyPixelHeight] as? CGFloat else { return 0 }
        let turned = ((p[kCGImagePropertyOrientation] as? Int) ?? 1) > 4  // portrait, stored on its side
        return turned ? h : w
    }
}

/// Draws the picture as a layer, so zooming and panning a 24 megapixel file stays smooth.
private final class ZoomCanvas: NSView {
    var onPicture: (() -> Void)?
    var picture: CGImage? {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contents = picture
            CATransaction.commit()
            onPicture?()
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contentsGravity = .resize
        layer?.minificationFilter = .trilinear
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func mouseDown(with event: NSEvent) {
        guard let scroll = enclosingScrollView as? ZoomScrollView else { return }
        if event.clickCount == 2 { scroll.toggle(at: convert(event.locationInWindow, from: nil)) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let scroll = enclosingScrollView, scroll.magnification > 1.01 else { return }
        NSCursor.closedHand.set()
        let clip = scroll.contentView, m = scroll.magnification
        var b = clip.bounds
        b.origin.x -= event.deltaX / m
        b.origin.y += (isFlipped ? -1 : 1) * event.deltaY / m
        clip.scroll(to: clip.constrainBoundsRect(b).origin)
        scroll.reflectScrolledClipView(clip)
    }

    override func mouseUp(with event: NSEvent) { NSCursor.arrow.set() }
}

/// Keeps a picture smaller than the window in the middle.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposed)
        guard let doc = documentView else { return r }
        if r.width > doc.frame.width { r.origin.x = (doc.frame.width - r.width) / 2 }
        if r.height > doc.frame.height { r.origin.y = (doc.frame.height - r.height) / 2 }
        return r
    }
}
