// Looks (LUTs) as a preview on the large picture. Picture files are never changed.
import SwiftUI
import AppKit
import CoreImage

struct Look: Identifiable, Equatable {
    let key: String
    /// The folder the file lies in, as a readable path ("SONY_A7II_CUSTOM").
    let group: String
    let size: Int
    let offset: Int
    let store: LutStore
    /// The path inside the chosen folder.
    let file: String
    /// TITLE from the .cube file.
    var title: String? = nil

    var id: String { file }
    /// Favourites by file name, so they stay when the folder is moved or reorganised.
    var favoriteKey: String { (file as NSString).lastPathComponent }
    /// Each LUT remembers its own strength.
    var strengthKey: String { file }
    var name: String { (title ?? key).replacingOccurrences(of: "_", with: " ") }
    /// "Real_Estate_5" -> "Real Estate", for "Gå til".
    var family: String {
        let words = name.split(separator: " ").filter { Int($0) == nil }
        return words.isEmpty ? name : words.joined(separator: " ")
    }
    static func == (a: Look, b: Look) -> Bool { a.id == b.id && a.store === b.store }
}

/// What the strip shows: "alle", "favoritter" or "g:" + a group.
enum LookFilter {
    static let all = "alle", favorites = "favoritter"
    static func group(_ g: String) -> String { "g:" + g }
}

/// Main thread.
final class Looks: ObservableObject {
    static let shared = Looks()

    /// The LUTs from the user's folder that are shown (log LUTs only when asked for).
    @Published private(set) var all: [Look] = []

    @Published var open = false { didSet { if open && !oldValue { refresh() } } }
    @Published var current: Look? { didSet { if oldValue != current { changed() } } }
    /// Temporarily off, to compare with the original.
    @Published var paused = false { didSet { if oldValue != paused { changed() } } }
    /// By the LUT's path in the folder. A LUT without one starts at 100 %.
    @Published var strengths: [String: Double] { didSet { prefs.set(strengths, forKey: "lutStrength"); changed() } }
    @Published var favorites: Set<String> { didSet { prefs.set(Array(favorites), forKey: "lookFavorites") } }
    @Published var filter = LookFilter.all
    /// LUTs for log video are hidden unless this is on.
    @Published var showLog: Bool { didSet { if oldValue != showLog { prefs.set(showLog, forKey: "showLogLUTs"); reload(force: true) } } }
    /// Small copy of the picture on screen, for the samples in the strip.
    @Published private(set) var sample: CGImage?
    /// The file last saved with a look; the save button then shows it in Finder for a while.
    @Published private(set) var saved: URL?
    @Published private(set) var saving = false
    @Published var problem: String?
    private var sampleTime = Date.distantPast
    private var sampleIsLive = false
    /// Goes up whenever the large picture must be drawn again.
    @Published private(set) var version = 0

    /// The user's own folder of .cube files, if one is chosen.
    @Published private(set) var folder: URL?
    @Published private(set) var loading = false
    /// Files in the folder that could not be used.
    @Published private(set) var skipped: [String] = []
    @Published private(set) var folderMissing = false
    /// Log LUTs left out.
    @Published private(set) var hiddenLog = 0
    /// Times the folder was read in full (not just checked). For the self-test.
    private(set) var reads = 0
    private var stamps: [LutFolder.Stamp]?
    private var stampsShowLog = false
    private var generation = 0
    private var activeObserver: NSObjectProtocol?

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private var filterCache: (key: String, filter: CIFilter)?

    private init() {
        strengths = (prefs.dictionary(forKey: "lutStrength") as? [String: Double]) ?? [:]
        favorites = Set(prefs.stringArray(forKey: "lookFavorites") ?? [])
        showLog = prefs.bool(forKey: "showLogLUTs")
        // A7TETHER_LUTDIR (tests) wins over the folder the user chose last time.
        let path = env["A7TETHER_LUTDIR"] ?? prefs.string(forKey: "lutFolder") ?? ""
        if !path.isEmpty { folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true) }
        reload(force: true)
        // Files added or deleted while the app was in the background show up when it comes back.
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                                queue: .main) { [weak self] _ in self?.refresh() }
    }

    /// Groups in the order they come.
    var groups: [String] {
        var seen = Set<String>()
        return all.map(\.group).filter { seen.insert($0).inserted }
    }

    var filters: [(tag: String, title: String)] {
        [(LookFilter.all, "Alle"), (LookFilter.favorites, "Favoritter")] + (groups.count > 1 ? groups.map { (LookFilter.group($0), $0) } : [])
    }

    var shown: [Look] {
        switch filter {
        case LookFilter.all: return all
        case LookFilter.favorites: return all.filter { favorites.contains($0.favoriteKey) }
        default: return all.filter { LookFilter.group($0.group) == filter }
        }
    }

    func strength(of look: Look) -> Double { strengths[look.strengthKey] ?? 1 }
    private func changed() { version += 1 }

    // MARK: The user's own folder

    /// Lets the user pick a folder of .cube files.
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Vælg"
        panel.message = "Vælg en mappe med LUT-filer (.cube). Undermapper kommer med."
        if let folder { panel.directoryURL = folder }
        if panel.runModal() == .OK, let url = panel.url { use(url) }
    }

    /// nil removes the folder.
    func use(_ url: URL?) {
        folder = url
        prefs.set(url?.path ?? "", forKey: "lutFolder")
        reload(force: true)
    }

    /// Looks at the folder again and reads it only if files were added, removed or changed.
    func refresh() { reload(force: false) }

    /// Reads the folder, off the main thread.
    func reload(force: Bool = true) {
        generation += 1
        let gen = generation
        guard let url = folder else {
            loading = false
            stamps = nil
            setFolderLooks(LutFolder.Result())
            return
        }
        let known = force || stampsShowLog != showLog ? nil : stamps, withLog = showLog
        if force { loading = true }
        DispatchQueue.global(qos: .userInitiated).async {
            let now = LutFolder.list(url)
            if let known, let now, known == now {
                DispatchQueue.main.async { if gen == self.generation { self.loading = false } }
                return
            }
            DispatchQueue.main.async { if gen == self.generation { self.loading = true } }
            let result = now == nil ? LutFolder.Result(missing: true) : LutFolder.read(url, stamps: now, includeLog: withLog)
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.loading = false
                self.reads += 1
                self.stamps = result.missing ? nil : result.stamps
                self.stampsShowLog = withLog
                self.setFolderLooks(result)
            }
        }
    }

    private func setFolderLooks(_ r: LutFolder.Result) {
        skipped = r.skipped
        folderMissing = r.missing
        hiddenLog = r.hiddenLog
        all = r.looks
        filterCache = nil
        // Read again: keep the look that is on, now from the new tables.
        if let c = current { current = all.first { $0.id == c.id } }
        if !filters.contains(where: { $0.tag == filter }) { filter = LookFilter.all }
        changed()
    }

    /// For the menu: "8 looks fra Mine LUTs. 2 filer sprunget over."
    var folderText: String {
        guard let folder else { return "Ingen LUT-mappe valgt." }
        if loading { return "Indlæser \(folder.lastPathComponent)…" }
        if folderMissing { return "Mappen \(folder.lastPathComponent) findes ikke længere." }
        var t = "\(all.count) looks fra \(folder.lastPathComponent)."
        if !skipped.isEmpty { t += " " + skippedText }
        return t
    }
    var skippedText: String { skipped.count == 1 ? "1 fil sprunget over." : "\(skipped.count) filer sprunget over." }
    var hiddenLogText: String { hiddenLog == 1 ? "1 log-LUT skjult (til video)" : "\(hiddenLog) log-LUTs skjult (til video)" }

    /// The table for Core Image, mixed with "no change" by strength.
    private func cube(_ look: Look, strength: Double) -> Data {
        let n = look.size, count = n * n * n, s = Float(strength), step = 1 / Float(n - 1)
        var out = [Float](repeating: 1, count: count * 4)
        look.store.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let p = UnsafeRawBufferPointer(rebasing: raw[(look.store.base + look.offset)...])
            var i = 0
            for b in 0..<n { for g in 0..<n { for r in 0..<n {
                let same = (Float(r) * step, Float(g) * step, Float(b) * step)
                func v(_ k: Int) -> Float { Float(UInt16(littleEndian: p.loadUnaligned(fromByteOffset: i * 6 + k * 2, as: UInt16.self))) / 65535 }
                out[i * 4] = same.0 + (v(0) - same.0) * s
                out[i * 4 + 1] = same.1 + (v(1) - same.1) * s
                out[i * 4 + 2] = same.2 + (v(2) - same.2) * s
                i += 1
            } } }
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Writes a copy of the picture with the look on, as a JPEG in full size, to "Med look" beside the original.
    func save(_ url: URL) {
        guard let look = current, !saving else { return }
        let strength = strength(of: look), table = cube(look, strength: strength)
        saving = true
        saved = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try self.write(url, look: look, strength: strength, table: table) }
            DispatchQueue.main.async {
                self.saving = false
                switch result {
                case .success(let file):
                    self.saved = file
                    PhotoStore.shared.reload()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { if self.saved == file { self.saved = nil } }
                case .failure(let error):
                    self.problem = "Billedet med look blev ikke gemt. " + error.localizedDescription
                }
            }
        }
    }

    private func write(_ url: URL, look: Look, strength: Double, table: Data) throws -> URL {
        let fm = FileManager.default
        guard let full = Camera.loadImage(url, maxPixels: 20_000)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let f = CIFilter(name: "CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": look.size, "inputCubeData": table, "inputColorSpace": space,
                kCIInputImageKey: CIImage(cgImage: full),
              ]), let image = f.outputImage,
              let done = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space)
        else { throw PhotoStoreError(text: "Originalen kunne ikke læses.") }
        let dir = url.deletingLastPathComponent().appendingPathComponent(PhotoStore.lookFolder, isDirectory: true)
        if !fm.fileExists(atPath: dir.path) { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
        let name = "\(url.deletingPathExtension().lastPathComponent) \(look.name) \(Int((strength * 100).rounded()))"
        var target = dir.appendingPathComponent(name + ".jpg"), n = 2
        while fm.fileExists(atPath: target.path) { target = dir.appendingPathComponent("\(name) (\(n)).jpg"); n += 1 }
        // Date, camera, lens and exposure follow along. The pixels are already the right way up.
        var info: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95, kCGImagePropertyOrientation: 1]
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            for k in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] { info[k] = p[k] }
            var tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            tiff[kCGImagePropertyTIFFOrientation] = 1
            info[kCGImagePropertyTIFFDictionary] = tiff
        }
        let half = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: half) }
        guard let out = CGImageDestinationCreateWithURL(half as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw PhotoStoreError(text: "Mappen kan ikke skrives i.")
        }
        CGImageDestinationAddImage(out, done, info as CFDictionary)
        guard CGImageDestinationFinalize(out) else { throw PhotoStoreError(text: "Er disken fuld?") }
        try fm.moveItem(at: half, to: target)
        return target
    }

    func render(_ picture: CGImage, look: Look, strength: Double) -> CGImage {
        let key = "\(look.id) \(strength)"
        let f: CIFilter
        if let c = filterCache, c.key == key { f = c.filter } else {
            guard let new = CIFilter(name: "CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": look.size, "inputCubeData": cube(look, strength: strength), "inputColorSpace": space,
            ]) else { return picture }
            f = new
        }
        let input = CIImage(cgImage: picture)
        f.setValue(input, forKey: kCIInputImageKey)
        guard let out = f.outputImage else { return picture }
        return context.createCGImage(out, from: input.extent, format: .RGBA8, colorSpace: space) ?? picture
    }

    /// The picture as it should be shown now.
    func applied(to picture: CGImage) -> CGImage {
        guard let look = current, !paused else { return picture }
        let strength = strength(of: look), key = "\(look.id) \(strength)"
        if filterCache?.key != key {
            filterCache = CIFilter(name: "CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": look.size, "inputCubeData": cube(look, strength: strength), "inputColorSpace": space,
            ]).map { (key, $0) }
        }
        return render(picture, look: look, strength: strength)
    }

    /// Tells the strip which picture is on screen. Live view gives a new sample now and then.
    func offer(_ picture: CGImage, live: Bool) {
        guard open || !live else { return }
        if live, sampleIsLive, Date().timeIntervalSince(sampleTime) < 4 { return }
        sampleTime = Date()
        sampleIsLive = live
        let w = 240, h = max(1, w * picture.height / max(picture.width, 1))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        ctx.interpolationQuality = .medium
        ctx.draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
        let small = ctx.makeImage()
        // May be called while SwiftUI is updating its views.
        DispatchQueue.main.async { self.sample = small }
    }
}

/// Button that opens and closes the strip.
struct LooksButton: View {
    @ObservedObject private var looks = Looks.shared

    var body: some View {
        Toggle(isOn: $looks.open) { Label("Looks", systemImage: "camera.filters") }
            .toggleStyle(.button)
            .help(looks.all.isEmpty && !looks.loading ? "Vælg en mappe med LUT-filer (.cube) for at se billedet med et look."
                  : "Se billedet med et look. Det er kun en forhåndsvisning, filen ændres ikke.")
    }
}

/// Shown on the large picture while a look is on, so it is never mistaken for the real file.
struct LookBadge: View {
    @ObservedObject private var looks = Looks.shared
    @ObservedObject private var zoom = Zoom.shared

    var body: some View {
        if PhotoStore.isLook(zoom.file) {
            Text("Gemt med look").foregroundColor(.white).padding(.horizontal, 6)
        } else if let look = looks.current {
            Button { looks.paused.toggle() } label: {
                Text(looks.paused ? "Original" : "\(look.name) \(Int((looks.strength(of: look) * 100).rounded())) % · kun visning")
            }
            .keyboardShortcut("k", modifiers: [])
            .help("Skift mellem look og original (K)")
        }
    }
}

private struct SaveLookButton: View {
    @ObservedObject private var looks = Looks.shared
    @ObservedObject private var zoom = Zoom.shared

    var body: some View {
        if let file = looks.saved {
            Button { NSWorkspace.shared.activateFileViewerSelecting([file]) } label: {
                Label("Gemt. Vis i Finder", systemImage: "checkmark")
            }
        } else {
            Button(looks.saving ? "Gemmer…" : "Gem med look") { if let url = zoom.file { looks.save(url) } }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(looks.saving || zoom.file == nil)
                .help(zoom.file == nil ? "Åbn et billede først. Live view kan ikke gemmes."
                      : "Gemmer en kopi i fuld størrelse i undermappen \"Med look\". Originalen røres ikke. (Cmd-S)")
        }
    }
}

/// The picture on screen in small, once for each look.
struct LookStrip: View {
    @ObservedObject private var looks = Looks.shared
    @ObservedObject private var zoom = Zoom.shared

    var body: some View {
        if looks.open, PhotoStore.isLook(zoom.file) {
            Text("Billedet er allerede gemt med et look. Åbn originalen for at prøve andre.")
                .font(.callout).foregroundColor(.secondary).frame(maxWidth: .infinity).frame(height: 60)
        } else if looks.open, looks.all.isEmpty {
            empty
        } else if looks.open {
            VStack(spacing: 6) {
                ScrollViewReader { scroll in
                    HStack(spacing: 10) {
                        filterPicker
                        Menu("Gå til") {
                            ForEach(families, id: \.self) { f in
                                Button(f) {
                                    if let first = looks.shown.first(where: { $0.family == f }) {
                                        withAnimation { scroll.scrollTo(first.id, anchor: .leading) }
                                    }
                                }
                            }
                        }
                        .fixedSize()
                        FolderMenu()
                        if looks.loading { ProgressView().controlSize(.small) }
                        LogToggle()
                        Spacer()
                        if let look = looks.current {
                            Text("Styrke").font(.caption).foregroundColor(.secondary)
                            Slider(value: Binding(get: { looks.strength(of: look) },
                                                  set: { looks.strengths[look.strengthKey] = ($0 * 20).rounded() / 20 }), in: 0...1)
                                .frame(width: 120)
                            Text("\(Int((looks.strength(of: look) * 100).rounded())) %").font(.caption).monospacedDigit()
                                .frame(width: 38, alignment: .trailing)
                            SaveLookButton()
                        }
                    }
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 8) {
                            if looks.shown.isEmpty {
                                Text("Ingen favoritter endnu. Klik på hjertet på et look.").font(.caption).foregroundColor(.secondary)
                                    .padding(.vertical, 30)
                            } else {
                                LookTile(look: nil)
                            }
                            ForEach(looks.shown) { LookTile(look: $0).id($0.id) }
                        }
                        .padding(.bottom, 8)
                    }
                    .frame(height: 112)
                }
            }
            .padding(.horizontal, 10).padding(.top, 8)
            .alert("Kunne ikke gemme", isPresented: Binding(get: { looks.problem != nil }, set: { if !$0 { looks.problem = nil } }),
                   presenting: looks.problem) { _ in Button("OK") {} } message: { Text($0) }
        }
    }

    /// No folder, or nothing usable in it: say what to do.
    private var empty: some View {
        HStack(spacing: 12) {
            Spacer()
            if looks.loading {
                ProgressView().controlSize(.small)
                Text("Indlæser LUT-filer…").foregroundColor(.secondary)
            } else {
                Image(systemName: "camera.filters").font(.title2).foregroundColor(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(looks.folder == nil ? "Ingen looks endnu." : looks.folderMissing ? "LUT-mappen findes ikke længere."
                         : "Ingen brugbare .cube-filer i \(looks.folder?.lastPathComponent ?? "mappen").")
                    Text(looks.skipped.isEmpty ? "Vælg en mappe med dine egne LUT-filer (.cube). Undermapper bliver til grupper."
                         : looks.skippedText + " Kun 3D LUT-filer kan bruges.")
                        .font(.caption).foregroundColor(.secondary)
                }
                Button("Vælg LUT-mappe") { looks.chooseFolder() }
                    .help("Mappen huskes til næste gang. Filerne bliver ikke ændret.")
                LogToggle()
            }
            Spacer()
        }
        .frame(maxWidth: .infinity).frame(height: 70)
    }

    @ViewBuilder private var filterPicker: some View {
        let items = looks.filters
        // Long group names do not fit side by side; then a menu.
        if items.count <= 6 && items.map(\.title.count).reduce(0, +) <= 32 {
            Picker("Vis", selection: $looks.filter) {
                ForEach(items, id: \.tag) { Text($0.title).tag($0.tag) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        } else {
            Picker("Vis", selection: $looks.filter) {
                ForEach(items, id: \.tag) { Text($0.title).tag($0.tag) }
            }
            .labelsHidden().fixedSize()
        }
    }

    private var families: [String] {
        var seen = Set<String>()
        return looks.shown.map(\.family).filter { seen.insert($0).inserted }.sorted()
    }
}

/// "12 log-LUTs skjult (til video)" and a switch to show them.
private struct LogToggle: View {
    @ObservedObject private var looks = Looks.shared

    var body: some View {
        if looks.hiddenLog > 0 || looks.showLog {
            if !looks.showLog {
                Text(looks.hiddenLogText).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
            }
            Toggle("Vis log-LUTs", isOn: $looks.showLog).toggleStyle(.checkbox).font(.caption).fixedSize()
                .help("LUTs til log-video (S-Log, LogC, V-Log ...) gør et normalt billede fladt og forkert. De er skjult som standard.")
        }
    }
}

/// Choose, read again or remove the user's own folder of LUTs.
private struct FolderMenu: View {
    @ObservedObject private var looks = Looks.shared

    var body: some View {
        Menu {
            Text(looks.folderText)
            Divider()
            Button("Skift LUT-mappe…") { looks.chooseFolder() }
            if let folder = looks.folder {
                Button("Indlæs mappen igen") { looks.reload() }
                Button("Vis mappen i Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                Button("Fjern LUT-mappe") { looks.use(nil) }
            }
        } label: {
            Label("LUT-mappe", systemImage: "folder")
        }
        .fixedSize()
        .help(looks.folder.map { $0.path + "\n" + looks.folderText + (looks.skipped.isEmpty ? "" : "\nSprunget over: "
              + looks.skipped.prefix(8).joined(separator: ", ")) } ?? "Vælg en mappe med dine egne LUT-filer (.cube).")
    }
}

private struct LookTile: View {
    let look: Look?
    @ObservedObject private var looks = Looks.shared

    init(look: Look?) { self.look = look }

    var body: some View {
        let on = looks.current == look
        VStack(spacing: 3) {
            ZStack {
                Color.gray.opacity(0.25)
                if let s = looks.sample {
                    LookSample(look: look, sample: s, strength: look.map { looks.strength(of: $0) } ?? 0).equatable()
                }
            }
            .frame(width: 124, height: 80).clipped()
            .overlay(Rectangle().stroke(on ? Color.accentColor : Color.clear, lineWidth: 3))
            .overlay(alignment: .topTrailing) {
                if let look {
                    let liked = looks.favorites.contains(look.favoriteKey)
                    Button { if liked { looks.favorites.remove(look.favoriteKey) } else { looks.favorites.insert(look.favoriteKey) } } label: {
                        Image(systemName: liked ? "heart.fill" : "heart").foregroundColor(liked ? .red : .white).shadow(radius: 2).padding(5)
                    }
                    .buttonStyle(.plain)
                    .help(liked ? "Fjern fra favoritter" : "Gør til favorit")
                }
            }
            Text(look?.name ?? "Uden look").font(.caption2).lineLimit(1).frame(width: 124)
                .foregroundColor(on ? .primary : .secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture { looks.paused = false; looks.current = look }
        .help(look?.file ?? "Vis billedet, som det er")
    }
}

/// Equatable, so a sample is only computed again when the picture, look or strength is another one.
private struct LookSample: View {
    let look: Look?
    let sample: CGImage
    let strength: Double

    var body: some View {
        let img = look.map { Looks.shared.render(sample, look: $0, strength: strength) } ?? sample
        Image(decorative: img, scale: 1).resizable().scaledToFill().frame(width: 124, height: 80).clipped()
    }
}
extension LookSample: Equatable {
    static func == (a: Self, b: Self) -> Bool { a.look == b.look && a.sample === b.sample && a.strength == b.strength }
}
