// Klientvisning: a clean window for the client on a TV, an Apple TV (AirPlay as a separate display) or any second screen.
// Black, no buttons. It shows the newest picture (with the active look, preview only), live view, or what the main window shows.
// Every control is in the main window: the "Klientvisning" menu and the small tv button. Nothing is decoded twice:
// live view shows the very frames the main window has, and the main window's pictures are reused when they are the same file.
import SwiftUI
import AppKit
import Combine

enum ClientSource: String, CaseIterable, Identifiable {
    case picture, live, follow
    var id: String { rawValue }
    var title: String {
        switch self {
        case .picture: return "Seneste billede"
        case .live: return "Live view"
        case .follow: return "Følg hovedvinduet"
        }
    }
}

/// A screen the window can be shown on. AirPlay displays used as a separate display are screens too.
struct ClientScreen: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
}

/// The window without buttons. Esc leaves full screen.
final class ClientNSWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) {
        if styleMask.contains(.fullScreen) || ClientDisplay.shared.fakeFullScreen { ClientDisplay.shared.leaveFullScreen() }
    }
}

final class ClientDisplay: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = ClientDisplay()

    @Published private(set) var isOpen = false
    @Published var source: ClientSource { didSet { prefs.set(source.rawValue, forKey: "clientSource"); refresh() } }
    /// The active look on pictures (preview only). Off shows the original.
    @Published var showLook: Bool { didSet { prefs.set(showLook, forKey: "clientLook"); refresh() } }
    @Published private(set) var screens: [ClientScreen] = []
    /// The screen the window is full screen on. nil: a normal window.
    @Published private(set) var chosen: CGDirectDisplayID?

    /// What the window shows now. Live view itself is drawn straight from Camera.live.
    @Published private(set) var showsLive = false
    @Published private(set) var picture: NSImage?
    /// Changes with every new picture, so the window can fade from the old one.
    @Published private(set) var pictureToken = 0
    /// For the tests: the picture before the look, and whether a look is on it.
    private(set) var original: CGImage?
    private(set) var lookOn = false
    private(set) var cursorHidden = false
    /// Tests: a made-up list of screens instead of NSScreen.screens, and no real full screen (it would take over the Mac).
    var testScreens: [ClientScreen]?
    private(set) var fakeFullScreen = false
    private let realFullScreen = env["A7TETHER_SELFTEST"] == nil

    private(set) var window: ClientNSWindow?
    private var subscriptions: [AnyCancellable] = []
    private var screenObserver: NSObjectProtocol?
    private var cursorTimer: Timer?
    private var lastMouse = NSPoint.zero
    private var lastMove = Date()
    private var placeLater = false  // a full screen change is going on; place the window when it is done
    private var changingFullScreen = false
    private var backToMain = false  // the chosen screen is gone
    private var shownURL: URL?
    private var shownKey = ""
    private var loadingURL: URL?
    private var loaded: (url: URL, image: NSImage)?

    private override init() {
        source = ClientSource(rawValue: prefs.string(forKey: "clientSource") ?? "") ?? .picture
        showLook = prefs.object(forKey: "clientLook") as? Bool ?? true
        super.init()
        screens = currentScreens()
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in self?.screensChanged() }
    }

    // MARK: Opening and closing

    func toggle() { isOpen ? close() : open() }

    func open() {
        if let w = window { w.makeKeyAndOrderFront(nil); return }
        let w = ClientNSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                               backing: .buffered, defer: false)
        w.title = "Klientvisning"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { w.standardWindowButton(b)?.isHidden = true }
        w.backgroundColor = .black
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary, .managed]
        w.minSize = NSSize(width: 320, height: 180)
        w.contentView = NSHostingView(rootView: ClientView(model: self))
        w.delegate = self
        window = w
        isOpen = true
        subscribe()
        refresh()
        // A screen chosen earlier this session, if it is still there; otherwise a normal window on the main screen.
        if chosen != nil, !screens.contains(where: { $0.id == chosen }) { chosen = nil }
        centerOnMain(w)
        w.makeKeyAndOrderFront(nil)
        place()
        startCursorTimer()
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        subscriptions = []
        cursorTimer?.invalidate()
        cursorTimer = nil
        window?.delegate = nil
        window = nil
        fakeFullScreen = false
        changingFullScreen = false  // closed in the middle of a full screen change: no "did" call will come
        placeLater = false
        backToMain = false
        isOpen = false
        picture = nil
        original = nil
        shownURL = nil
        shownKey = ""
        loaded = nil
    }

    // MARK: Screens

    private func currentScreens() -> [ClientScreen] {
        if let t = testScreens { return t }
        return NSScreen.screens.compactMap { s in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map { ClientScreen(id: $0, name: s.localizedName) }
        }
    }

    private func nsScreen(_ id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id }
    }

    /// Screens came or went (an AirPlay display is turned on or off). A screen that is gone sends the window back to the main screen.
    func screensChanged() {
        screens = currentScreens()
        if let c = chosen, !screens.contains(where: { $0.id == c }) {
            chosen = nil
            backToMain = true
            place()
        }
    }

    /// "Vis på <skærm>": full screen on that screen. nil: a normal window.
    func show(on id: CGDirectDisplayID?) {
        chosen = id.flatMap { id in screens.contains { $0.id == id } ? id : nil }
        if window == nil { open() } else { place() }
    }

    func leaveFullScreen() { show(on: nil) }

    var isFullScreen: Bool { fakeFullScreen || window?.styleMask.contains(.fullScreen) == true }

    private func centerOnMain(_ w: NSWindow) {
        guard let s = NSScreen.main ?? NSScreen.screens.first else { return }
        let size = NSSize(width: min(960, s.visibleFrame.width * 0.8), height: min(540, s.visibleFrame.height * 0.8))
        w.setFrame(NSRect(x: s.visibleFrame.midX - size.width / 2, y: s.visibleFrame.midY - size.height / 2,
                          width: size.width, height: size.height), display: true)
    }

    /// Puts the window where it should be: full screen on the chosen screen, or a normal window.
    private func place() {
        guard let w = window else { return }
        if changingFullScreen { placeLater = true; return }
        let target = chosen.flatMap { nsScreen($0) } ?? (chosen != nil && !realFullScreen ? NSScreen.main : nil)
        if let t = target {
            if isFullScreen, w.screen == t { return }
            if isFullScreen { exitFullScreen(w); return }
            w.setFrame(NSRect(x: t.visibleFrame.midX - 480, y: t.visibleFrame.midY - 270, width: 960, height: 540), display: true)
            if realFullScreen { w.toggleFullScreen(nil) } else { fakeFullScreen = true; w.setFrame(t.frame, display: true) }
        } else {
            if isFullScreen { exitFullScreen(w); return }
            // The screen it was on is gone: back to the main screen as a normal window.
            if backToMain || w.screen == nil || !NSScreen.screens.contains(where: { $0 == w.screen }) { centerOnMain(w) }
            backToMain = false
        }
    }

    private func exitFullScreen(_ w: NSWindow) {
        if realFullScreen { placeLater = true; w.toggleFullScreen(nil) } else { fakeFullScreen = false; centerOnMain(w) }
    }

    func windowWillEnterFullScreen(_ notification: Notification) { changingFullScreen = true }
    func windowWillExitFullScreen(_ notification: Notification) { changingFullScreen = true }
    func windowDidEnterFullScreen(_ notification: Notification) { fullScreenDone() }
    func windowDidExitFullScreen(_ notification: Notification) {
        // Esc or the system left full screen: the window stays a normal window.
        if !placeLater { chosen = nil }
        fullScreenDone()
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { chosen = nil; fullScreenDone() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { fullScreenDone() }

    private func fullScreenDone() {
        changingFullScreen = false
        if placeLater { placeLater = false; DispatchQueue.main.async { self.place() } }
    }

    // MARK: What is shown

    private func subscribe() {
        let cam = Camera.shared, store = PhotoStore.shared
        let changes: [AnyPublisher<Void, Never>] = [
            cam.$shownShot.map { _ in () }.eraseToAnyPublisher(),
            cam.$shownPhoto.map { _ in () }.eraseToAnyPublisher(),
            cam.$latestPhoto.map { _ in () }.eraseToAnyPublisher(),
            cam.$arriving.map { _ in () }.eraseToAnyPublisher(),
            store.$shotsByFolder.map { _ in () }.eraseToAnyPublisher(),
            store.$activeFolder.map { _ in () }.eraseToAnyPublisher(),
        ]
        // A look slider sends many changes: draw once it rests for a moment.
        let settled: [AnyPublisher<Void, Never>] = [
            Looks.shared.$version.map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: prefs).map { _ in () }.eraseToAnyPublisher(),
        ]
        // @Published tells before the value changes: look one turn later.
        subscriptions = [
            Publishers.MergeMany(changes).receive(on: RunLoop.main).sink { [weak self] in self?.refresh() },
            Publishers.MergeMany(settled).debounce(for: .milliseconds(60), scheduler: RunLoop.main).sink { [weak self] in self?.refresh() },
        ]
    }

    /// Main thread. Works out what to show and puts the look on a picture. Never runs for live view frames.
    func refresh() {
        guard window != nil else { return }
        let cam = Camera.shared
        var live = source == .live
        var image: NSImage?, url: URL?
        if source == .follow {
            if let shot = cam.shownShot { image = cam.shownPhoto; url = shot.display }
            else if prefs.bool(forKey: "showLatest") { image = cam.arriving ?? cam.latestPhoto; url = cam.arriving == nil ? cam.latestShot?.display : nil }
            else { live = true }
        } else if source == .picture {
            if let a = cam.arriving { image = a } else if let newest = cam.shots.first {
                url = newest.display
                if cam.latestShot?.display == newest.display, let p = cam.latestPhoto { image = p }  // the main window has it already
                else if loaded?.url == newest.display { image = loaded?.image }
                else { load(newest.display) }
            }
        }
        if showsLive != live { showsLive = live }
        guard !live else { return }
        guard let img = image else {
            if url == nil, picture != nil, loadingURL == nil { setPicture(nil, original: nil, url: nil, key: "") }
            return
        }
        let looks = Looks.shared
        let withLook = showLook && !PhotoStore.isLook(url) && looks.current != nil && !looks.paused
        let key = "\(ObjectIdentifier(img)) \(withLook ? looks.version : -1)"
        guard key != shownKey, let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        // The look is drawn on the main thread (Looks is not thread safe), so only on as many pixels as the window shows.
        let out = withLook ? looks.applied(to: Self.smaller(cg, to: windowPixels)) : cg
        lookOn = withLook
        setPicture(NSImage(cgImage: out, size: NSSize(width: out.width, height: out.height)), original: cg, url: url, key: key)
    }

    /// The window's longest side in pixels, at least 1280 and at most 2400.
    private var windowPixels: Int {
        guard let w = window else { return 2400 }
        return Int(min(max(max(w.frame.width, w.frame.height) * w.backingScaleFactor, 1280), 2400))
    }

    static func smaller(_ cg: CGImage, to longest: Int) -> CGImage {
        let side = max(cg.width, cg.height)
        guard side > longest else { return cg }
        let w = max(1, cg.width * longest / side), h = max(1, cg.height * longest / side)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cg.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? cg
    }

    private func setPicture(_ img: NSImage?, original cg: CGImage?, url: URL?, key: String) {
        let newPicture = url != shownURL || picture == nil || img == nil
        shownKey = key
        shownURL = url
        original = cg
        picture = img
        if newPicture { pictureToken += 1 }  // a look switched on or off changes without a fade
    }

    /// The newest picture when the main window does not have it (it shows live view). Decoded once per picture.
    private func load(_ url: URL) {
        guard loadingURL != url else { return }
        loadingURL = url
        DispatchQueue.global(qos: .userInitiated).async {
            let img = Camera.loadImage(url, maxPixels: 2400)
            DispatchQueue.main.async {
                guard self.loadingURL == url else { return }
                self.loadingURL = nil
                if let img { self.loaded = (url, img) }
                self.refresh()
            }
        }
    }

    // MARK: Cursor

    /// Hides the cursor over the window after 2 s without movement. It comes back when the mouse moves.
    private func startCursorTimer() {
        cursorTimer?.invalidate()
        lastMove = Date()
        cursorTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkCursor() }
    }

    func checkCursor(now: Date = Date(), mouse: NSPoint? = nil) {
        guard let w = window, w.isVisible else { return }
        let p = mouse ?? NSEvent.mouseLocation
        if p != lastMouse { lastMouse = p; lastMove = now; cursorHidden = false; return }
        if !cursorHidden, now.timeIntervalSince(lastMove) >= 2, w.frame.contains(p) {
            NSCursor.setHiddenUntilMouseMoves(true)
            cursorHidden = true
        }
    }
}

// MARK: - The window's content: black, no buttons

struct ClientView: View {
    @ObservedObject var model: ClientDisplay

    var body: some View {
        ZStack {
            Color.black
            if model.showsLive {
                ClientLive(live: Camera.shared.live)
            } else if let p = model.picture {
                Image(nsImage: p).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .id(model.pictureToken)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.6), value: model.pictureToken)
        .animation(.easeInOut(duration: 0.3), value: model.showsLive)
        .ignoresSafeArea()
    }
}

/// Only this view redraws for every live view frame: the frame the main window already decoded, turned like there.
struct ClientLive: View {
    @ObservedObject var live: LiveFrame
    @AppStorage("rotation", store: prefs) private var rotation = 0

    var body: some View {
        GeometryReader { g in
            if let f = live.image {
                let upright = rotation == 90 || rotation == 270
                Image(nsImage: f).resizable().aspectRatio(contentMode: .fit)
                    .frame(width: upright ? g.size.height : g.size.width, height: upright ? g.size.width : g.size.height)
                    .rotationEffect(.degrees(Double(rotation)))
                    .frame(width: g.size.width, height: g.size.height)
            }
        }
    }
}

// MARK: - Controls in the main window (menu and the small tv button)

/// The menu items, used both in the menu bar and in the tv button's menu.
/// Only the menu bar has the shortcut, so Cmd-Shift-K never toggles twice.
struct ClientMenuItems: View {
    @ObservedObject var model = ClientDisplay.shared
    var shortcut = false

    var body: some View {
        Button(model.isOpen ? "Luk klientvisning" : "Åbn klientvisning") { model.toggle() }
            .keyboardShortcut(shortcut ? KeyboardShortcut("k", modifiers: [.command, .shift]) : nil)
        Divider()
        Picker("Vis", selection: $model.source) {
            ForEach(ClientSource.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.inline)
        Toggle("Vis billeder med look", isOn: $model.showLook)
        if model.screens.count > 1 {
            Divider()
            ForEach(model.screens) { s in
                Button((model.chosen == s.id ? "✓ " : "") + "Vis på \(s.name)") { model.show(on: s.id) }
            }
            Button((model.isOpen && model.chosen == nil ? "✓ " : "") + "Vis i vindue") { model.show(on: nil) }
        }
    }
}

struct ClientCommands: Commands {
    var body: some Commands {
        CommandMenu("Klientvisning") { ClientMenuItems(shortcut: true) }
    }
}

/// The small button in the main window: click opens or closes, the arrow shows the choices.
struct ClientButton: View {
    @ObservedObject private var model = ClientDisplay.shared

    var body: some View {
        Menu {
            ClientMenuItems()
        } label: {
            Label("Klientvisning", systemImage: model.isOpen ? "tv.fill" : "tv").labelStyle(.iconOnly)
        } primaryAction: { model.toggle() }
        .fixedSize()
        .help("Klientvisning til tv eller anden skærm (Cmd-Shift-K)")
    }
}
