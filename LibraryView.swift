// "Alle billeder": browse folders, mark picks and move pictures to the Trash. No camera code here.
import AppKit
import Combine
import SwiftUI

/// One shot in the grid. The id is the path without extension, so it stays the same when the JPEG lands after the RAW.
struct LibraryItem: Identifiable, Equatable {
    let id: String
    let shot: Shot
    init(_ shot: Shot) {
        self.shot = shot
        id = Self.key(shot.display)
    }
    static func key(_ url: URL) -> String { url.deletingLastPathComponent().path + "/" + Shot.groupName(url) }
    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.shot.files == b.shot.files }
    var badge: String? { shot.hasRaw ? (shot.hasJpeg ? "RAW+JPG" : "RAW") : nil }
}

enum LibraryNaming: Identifiable, Equatable {
    case create, rename(String)
    var id: String { if case .rename(let old) = self { return "rename " + old } else { return "create" } }
}

/// State and rules of the page (main thread). Every action works on `targets`, which only holds pictures in `items`.
final class LibraryModel: ObservableObject {
    static let shared = LibraryModel(store: .shared)

    let store: PhotoStore
    /// The pictures shown now, newest first.
    @Published private(set) var items: [LibraryItem] = []
    @Published private(set) var folder: String?
    @Published private(set) var onlyPicks = false
    @Published private(set) var selected: Set<String> = []
    @Published private(set) var large: String?
    @Published private(set) var largeImage: NSImage?
    /// The full picture is in place, not just the quick preview.
    @Published private(set) var largeReady = false
    @Published private(set) var largeFailed = false
    @Published var naming: LibraryNaming?
    @Published var nameText = ""
    @Published private(set) var nameError: String?

    let scrollTo = PassthroughSubject<String, Never>()
    weak var window: NSWindow?
    /// The latest mouse click in the window. NSApp.currentEvent can be another event by the time a tap is handled.
    var mouseUp: NSEvent?
    var lastClick: (NSEvent.ModifierFlags, Int) {
        guard let e = mouseUp, ProcessInfo.processInfo.systemUptime - e.timestamp < 1 else { return ([], 1) }
        return (e.modifierFlags, e.clickCount)
    }
    /// Replaceable in tests.
    lazy var confirm: (String, String, @escaping (Bool) -> Void) -> Void = { [weak self] in self?.askInSheet($0, $1, then: $2) }
    lazy var report: (String, String) -> Void = { [weak self] in self?.tellInSheet($0, $1) }

    private var anchor: String?
    private var asking = false
    private var trashing: Set<String> = []
    private var expectedFolder: String?
    private var largeURL: URL?
    private var loading: [DispatchWorkItem] = []
    private let loader = DispatchQueue(label: "library.large", qos: .userInitiated)
    private var subscriptions: Set<AnyCancellable> = []

    init(store: PhotoStore) {
        self.store = store
        // objectWillChange fires before the change, so look again right after it.
        store.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.refresh() }
            .store(in: &subscriptions)
    }

    // MARK: What is shown

    func refresh() {
        if let f = folder {
            if f == PhotoStore.lookKey(nil) || f.hasSuffix("/" + PhotoStore.lookFolder) {
                // The last copy is gone, or its folder has got another name.
                if store.shots(in: f).isEmpty { folder = nil }
            } else if f == store.activeFolder || store.folders.contains(where: { $0.name == f }) {
                expectedFolder = nil
            } else if f != expectedFolder {
                folder = nil
            }
        }
        if !trashing.isEmpty { trashing.formIntersection((store.shots(in: nil) + store.shots(in: PhotoStore.lookKey(nil))).map { LibraryItem.key($0.display) }) }
        let picked = store.picked
        let old = items
        let new = store.shots(in: folder).filter { !onlyPicks || picked.contains($0.display) }
            .map { LibraryItem($0) }.filter { !trashing.contains($0.id) }
        let ids = Set(new.map(\.id))
        let next = large.flatMap { ids.contains($0) ? $0 : Self.neighbour(of: $0, in: old, stillThere: ids) }

        if new != old { items = new }
        if !selected.isSubset(of: ids) { selected.formIntersection(ids) }
        if let a = anchor, !ids.contains(a) { anchor = nil }
        if large != nil {
            if let next { open(next) } else { closeLarge() }
        }
    }

    /// The picture to show when `id` is gone: the next one in the old order, else the one before.
    static func neighbour(of id: String, in old: [LibraryItem], stillThere: Set<String>) -> String? {
        guard let i = old.firstIndex(where: { $0.id == id }) else { return nil }
        return old[(i + 1)...].first { stillThere.contains($0.id) }?.id ?? old[..<i].last { stillThere.contains($0.id) }?.id
    }

    func show(folder name: String?) {
        folder = name
        selected = []
        anchor = nil
        refresh()
    }

    func setOnlyPicks(_ on: Bool) {
        onlyPicks = on
        refresh()
    }

    // MARK: Selection

    func click(_ id: String, command: Bool = false, shift: Bool = false) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if shift, let a = anchor, let j = items.firstIndex(where: { $0.id == a }) {
            let range = Set(items[min(i, j)...max(i, j)].map(\.id))
            selected = command ? selected.union(range) : range
            return
        }
        if command {
            selected.formSymmetricDifference([id])
        } else {
            selected = [id]
        }
        anchor = id
    }

    func selectAll() { selected = Set(items.map(\.id)) }

    func clearSelection() {
        selected = []
        anchor = nil
    }

    /// What buttons and keys act on: the large picture, or the selection.
    var targets: [Shot] {
        if let large { return items.filter { $0.id == large }.map(\.shot) }
        return selected.isEmpty ? [] : items.filter { selected.contains($0.id) }.map(\.shot)
    }

    var targetsArePicked: Bool {
        let t = targets
        return !t.isEmpty && t.allSatisfy { store.picked.contains($0.display) }
    }

    // MARK: Large view

    func open(_ id: String) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        if large != id { large = id }
        if selected != [id] { selected = [id] }
        anchor = id
        guard largeURL != item.shot.display else { return }
        let url = item.shot.display
        cancelLoading()
        largeURL = url
        largeImage = nil
        largeReady = false
        largeFailed = false
        scrollTo.send(id)
        // At once: the small thumbnail. Then the preview inside a RAW file, then the full picture.
        largeImage = ThumbStore.shared.thumb(url).image
        if !item.shot.hasJpeg { load(url, last: false) { Camera.loadThumb(url, maxPixels: 2400) } }
        load(url, last: true) { Camera.loadImage(url, maxPixels: 2400) }
    }

    /// One at a time in the background. Jobs the user has moved on from are cancelled or ignored.
    private func load(_ url: URL, last: Bool, _ read: @escaping () -> NSImage?) {
        let job = DispatchWorkItem { [weak self] in
            let image = read()
            DispatchQueue.main.async {
                guard let self, self.largeURL == url else { return }
                if let image { self.largeImage = image }
                self.largeReady = last
                self.largeFailed = last && self.largeImage == nil
            }
        }
        loading.append(job)
        loader.async(execute: job)
    }

    private func cancelLoading() {
        loading.forEach { $0.cancel() }
        loading = []
    }

    func openSelected() {
        if let first = items.first(where: { selected.contains($0.id) }) { open(first.id) }
    }

    func closeLarge() {
        cancelLoading()
        large = nil
        Zoom.shared.reset()
        largeURL = nil
        largeImage = nil
        largeReady = false
        largeFailed = false
    }

    var largeIndex: Int? { large.flatMap { id in items.firstIndex { $0.id == id } } }

    func step(_ delta: Int) {
        if let i = largeIndex, items.indices.contains(i + delta) { open(items[i + delta].id) }
    }

    // MARK: Actions

    func togglePick() { setPicked(targets, !targetsArePicked) }

    func setPicked(_ shots: [Shot], _ on: Bool) {
        guard !shots.isEmpty else { return }
        store.setPicked(shots, on)
        refresh()
    }

    func askDelete() {
        refresh()
        let ids = Set(targets.map { LibraryItem.key($0.display) })
        guard !ids.isEmpty, !asking else { return }
        asking = true
        let starred = targets.contains { store.picked.contains($0.display) }
        confirm("Flyt \(Self.pictures(ids.count)) til papirkurven?",
                "Både RAW og JPEG bliver flyttet. "
                    + (starred ? "Det samme gør kopien i \"\(PhotoStore.starFolder)\". " : "")
                    + "Du kan hente dem tilbage fra Papirkurven. "
                    + "Kameraets hukommelseskort bliver ikke rørt.") { [weak self] yes in
            self?.asking = false
            if yes { self?.delete(ids) }
        }
    }

    private func delete(_ ids: Set<String>) {
        refresh()
        let shots = items.filter { ids.contains($0.id) }.map(\.shot)
        guard !shots.isEmpty else { return }
        let gone = Set(shots.map { LibraryItem.key($0.display) })
        trashing.formUnion(gone)  // hidden at once, so they cannot be deleted twice
        refresh()
        store.trash(shots) { [weak self] failed in
            guard let self else { return }
            // Anything still on disk comes back into view.
            let left = shots.filter { $0.files.contains { FileManager.default.fileExists(atPath: $0.path) } }
            self.trashing.subtract(left.map { LibraryItem.key($0.display) })
            self.refresh()
            guard !failed.isEmpty else { return }
            let names = failed.prefix(6).map(\.lastPathComponent).joined(separator: "\n")
            self.report(failed.count == 1 ? "1 fil kunne ikke flyttes til papirkurven" : "\(failed.count) filer kunne ikke flyttes til papirkurven",
                        names + (failed.count > 6 ? "\nog \(failed.count - 6) mere" : ""))
        }
    }

    func reveal() {
        let files = targets.flatMap(\.files)
        if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
    }

    func openInPreview() {
        let urls = targets.map(\.display)
        guard !urls.isEmpty else { return }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else {
            urls.forEach { NSWorkspace.shared.open($0) }
            return
        }
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Folders

    func revealFolder(_ name: String?) {
        var url = store.root
        if let name, FileManager.default.fileExists(atPath: url.appendingPathComponent(name).path) {
            url.appendPathComponent(name)
        }
        if !NSWorkspace.shared.open(url) { NSSound.beep() }
    }

    func startNaming(_ kind: LibraryNaming) {
        nameError = nil
        if case .rename(let old) = kind { nameText = old } else { nameText = "" }
        naming = kind
    }

    func finishNaming() {
        guard let naming else { return }
        do {
            switch naming {
            case .create:
                let name = try store.createFolder(nameText)
                expectedFolder = name
                show(folder: name)
            case .rename(let old):
                if nameText != old {
                    let name = try store.renameFolder(old, to: nameText)
                    if folder == old {
                        expectedFolder = name
                        show(folder: name)
                    }
                }
            }
            self.naming = nil
        } catch {
            nameError = error.localizedDescription
        }
    }

    // MARK: Keys

    /// Returns true when the key was used.
    func key(_ code: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags, isRepeat: Bool, close: () -> Void) -> Bool {
        let mods = modifiers.intersection([.command, .shift, .option, .control])
        if mods == .command, characters == "a", large == nil {
            selectAll()
            return true
        }
        let isDelete = code == 51 || code == 117
        guard mods.isEmpty || (isDelete && mods == .command) else { return false }
        if large != nil, code == 123 || code == 124 {
            step(code == 123 ? -1 : 1)
            return true
        }
        if isRepeat { return isDelete || code == 53 || characters == "u" }
        switch code {
        case 53:
            if large != nil { closeLarge() } else if !selected.isEmpty { clearSelection() } else { close() }
        case 36, 76:
            guard large == nil, !selected.isEmpty else { return false }
            openSelected()
        case 51, 117:
            guard !targets.isEmpty else { return false }
            askDelete()
        default:
            guard characters?.lowercased() == "u", !targets.isEmpty else { return false }
            togglePick()
        }
        return true
    }

    // MARK: Dialogs

    static func pictures(_ n: Int) -> String { n == 1 ? "1 billede" : "\(n) billeder" }

    private func askInSheet(_ title: String, _ text: String, then done: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "Flyt til papirkurven")
        alert.addButton(withTitle: "Annullér").keyEquivalent = "\u{1b}"
        present(alert) { done($0 == .alertFirstButtonReturn) }
    }

    private func tellInSheet(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        present(alert) { _ in }
    }

    private func present(_ alert: NSAlert, then done: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window { alert.beginSheetModal(for: window, completionHandler: done) } else { done(alert.runModal()) }
    }
}

// MARK: - Page

struct LibraryView: View {
    @ObservedObject private var store: PhotoStore
    @ObservedObject private var model: LibraryModel
    let close: () -> Void

    init(close: @escaping () -> Void) {
        self.init(model: .shared, close: close)
    }

    init(model: LibraryModel, close: @escaping () -> Void) {
        self.model = model
        store = model.store
        self.close = close
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                toolbar
                Divider()
                HStack(spacing: 0) {
                    LibrarySidebar(model: model, store: store).frame(width: 220)
                    Divider()
                    VStack(spacing: 0) {
                        gridHeader
                        Divider()
                        if model.items.isEmpty { emptyState } else { LibraryGrid(model: model, store: store) }
                    }
                }
            }
            .accessibilityHidden(model.large != nil)
            if let i = model.largeIndex {
                LibraryLarge(model: model, store: store, item: model.items[i], index: i)
            }
        }
        .frame(minWidth: 1180, minHeight: 660)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(LibraryKeys(model: model, close: close))
        .sheet(item: $model.naming) { LibraryNameSheet(model: model, kind: $0) }
        .alert("Der var et problem med stjernerne", isPresented: Binding(
            get: { store.problem != nil }, set: { if !$0 { store.problem = nil } }), presenting: store.problem) { _ in
            Button("OK") {}
        } message: { Text($0) }
        .onAppear {
            model.refresh()
            store.reload()
        }
        .onDisappear { model.closeLarge() }
    }

    private var toolbar: some View {
        let none = model.targets.isEmpty
        return HStack(spacing: 8) {
            Button { close() } label: { Label("Tilbage til kameraet", systemImage: "chevron.left") }
            Text(LibraryModel.pictures(model.items.count)).foregroundColor(.secondary).padding(.leading, 8)
            if !model.selected.isEmpty { Text("\(model.selected.count) valgt").fontWeight(.semibold) }
            Spacer()
            Button { model.togglePick() } label: {
                Label(model.targetsArePicked ? "Fjern stjerne" : "Stjernemarkér",
                      systemImage: model.targetsArePicked ? "star.slash" : "star")
            }
            .disabled(none).help("Genvej: U")
            Button("Vis i Finder") { model.reveal() }.disabled(none)
            Button("Åbn i Preview") { model.openInPreview() }.disabled(none)
            Button { model.askDelete() } label: { Label("Slet…", systemImage: "trash") }
                .disabled(none).help("Genvej: Slettetasten")
        }
        .lineLimit(1)
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    private var gridHeader: some View {
        HStack(spacing: 12) {
            Text(folderTitle).font(.headline).lineLimit(1).truncationMode(.middle)
            Spacer()
            Picker("Vis", selection: Binding(get: { model.onlyPicks }, set: { model.setOnlyPicks($0) })) {
                Text("Alle").tag(false)
                Text("Kun stjerner").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            LibrarySizeSlider()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private var folderTitle: String {
        guard let f = model.folder else { return "Alle billeder" }
        if f == PhotoStore.lookKey(nil) { return "Alle med look" }
        return f.replacingOccurrences(of: "/", with: " · ")
    }

    private var emptyState: some View {
        let nothing = store.folders.allSatisfy { $0.count == 0 }
        let icon = nothing ? "photo.on.rectangle" : model.onlyPicks ? "star" : "folder"
        let title = nothing ? "Ingen billeder endnu"
            : model.onlyPicks ? "Ingen stjernemarkerede billeder" : "Ingen billeder i mappen"
        let hint = nothing ? "Gå tilbage til kameraet, og tag det første billede."
            : model.onlyPicks ? "Klik på stjernen på et billede, eller vælg det og tryk U."
            : model.folder == store.activeFolder ? "Nye billeder fra kameraet bliver gemt her."
            : "Vælg \"Gem nye billeder her\", hvis de næste billeder skal i mappen."
        return VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 40))
            Text(title).font(.title3).foregroundColor(.primary)
            Text(hint)
        }
        .foregroundColor(.secondary).multilineTextAlignment(.center).padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct LibrarySizeSlider: View {
    @AppStorage("libraryTile", store: prefs) private var tile = 190.0

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo").font(.caption)
            Slider(value: $tile, in: 120...420).frame(width: 130).accessibilityLabel("Størrelse på billeder")
            Image(systemName: "photo").font(.title3)
        }
        .foregroundColor(.secondary).help("Størrelse på billeder")
    }
}

// MARK: - Folders

private struct LibrarySidebar: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var store: PhotoStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 2) {
                    row(nil, icon: "photo.on.rectangle", count: store.folders.reduce(0) { $0 + $1.count })
                    let looks = store.shots(in: PhotoStore.lookKey(nil)).count
                    if looks > 0 { row(PhotoStore.lookKey(nil), title: "Alle med look", icon: "camera.filters", count: looks) }
                    Divider().padding(.vertical, 4)
                    ForEach(store.folders) { f in
                        row(f.name, icon: "folder", count: f.count).contextMenu { actions(f.name) }
                        if let some = store.looksByFolder[f.name] {
                            row(PhotoStore.lookKey(f.name), title: PhotoStore.lookFolder, icon: "camera.filters", count: some.count)
                                .padding(.leading, 18)
                        }
                    }
                }
                .padding(8)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Button { model.startNaming(.create) } label: { Label("Ny mappe…", systemImage: "folder.badge.plus") }
                actions(model.folder)
            }
            .buttonStyle(.borderless).labelStyle(AlignedLabel())
            .padding(12)
        }
    }

    @ViewBuilder private func actions(_ name: String?) -> some View {
        Button { if let name { model.startNaming(.rename(name)) } } label: { Label("Omdøb…", systemImage: "pencil") }
            .disabled(name == nil || name?.contains("/") == true)
        Button { if let name { store.setActive(name) } } label: {
            Label("Gem nye billeder her", systemImage: "square.and.arrow.down")
        }
        .disabled(name == nil || name == store.activeFolder || name?.contains("/") == true)
        Button { model.revealFolder(name) } label: { Label("Vis i Finder", systemImage: "magnifyingglass") }
    }

    private func row(_ name: String?, title: String? = nil, icon: String, count: Int) -> some View {
        let chosen = model.folder == name
        return Button { model.show(folder: name) } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title ?? name ?? "Alle billeder").lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
                    if let name, name == store.activeFolder {
                        Text("Gemmer her").font(.caption.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color(red: 0.1, green: 0.5, blue: 0.25)))
                            .foregroundColor(.white)
                    }
                }
                Spacer(minLength: 4)
                Text("\(count)").monospacedDigit().foregroundColor(.secondary)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(chosen ? Color.accentColor.opacity(0.25) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title ?? name ?? "Alle billeder")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Icons in one column, so the texts line up.
private struct AlignedLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon.frame(width: 20)
            configuration.title
        }
    }
}

private struct LibraryNameSheet: View {
    @ObservedObject var model: LibraryModel
    let kind: LibraryNaming

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(kind == .create ? "Ny mappe" : "Omdøb mappe").font(.headline)
            TextField("Navn på mappen", text: $model.nameText).textFieldStyle(.roundedBorder)
            if let error = model.nameError {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if kind == .create {
                Text("Nye billeder fra kameraet bliver gemt i mappen.").font(.callout).foregroundColor(.secondary)
            }
            HStack {
                Spacer()
                Button("Annullér") { model.naming = nil }.keyboardShortcut(.cancelAction)
                Button(kind == .create ? "Opret" : "Omdøb") { model.finishNaming() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.nameText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20).frame(width: 380)
    }
}

// MARK: - Grid

private struct LibraryGrid: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var store: PhotoStore
    @AppStorage("libraryTile", store: prefs) private var tile = 190.0

    var body: some View {
        GeometryReader { geo in
            let gap: CGFloat = 12
            let width = max(100, geo.size.width - 2 * gap - 16)  // room for a visible scroll bar
            let columns = max(1, Int((width + gap) / (tile + gap)))
            let cell = ((width - gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(cell), spacing: gap), count: columns), spacing: gap) {
                        ForEach(model.items) { item in
                            LibraryCell(model: model, item: item, height: (cell * 2 / 3).rounded(),
                                        selected: model.selected.contains(item.id),
                                        picked: store.picked.contains(item.shot.display))
                        }
                    }
                    .padding(gap)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                    .background(Color.clear.contentShape(Rectangle()).onTapGesture { model.clearSelection() })
                }
                .onReceive(model.scrollTo) { proxy.scrollTo($0) }
            }
        }
        .id("\(model.onlyPicks) \(model.folder ?? "")")  // a new folder or filter starts at the top
    }
}

private struct LibraryCell: View {
    let model: LibraryModel
    let item: LibraryItem
    let height: CGFloat
    let selected: Bool
    let picked: Bool

    var body: some View {
        VStack(spacing: 4) {
            ThumbView(url: item.shot.display, height: height)
                .id(item.shot.display)
                .overlay(Rectangle().strokeBorder(selected ? Color.white : .clear, lineWidth: 6))  // sets the blue off from blue pictures
                .overlay(Rectangle().strokeBorder(selected ? Color.blue : .clear, lineWidth: 4))
                .overlay(alignment: .bottomLeading) {
                    if let badge = item.badge {
                        Text(badge).font(.system(size: 9, weight: .semibold)).padding(3)
                            .background(Color.black.opacity(0.6)).foregroundColor(.white).padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) { star }
            Text(item.shot.id).font(.caption).lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Color.blue : .clear))
                .foregroundColor(selected ? .white : .primary)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            let (mods, count) = model.lastClick
            let plain = !mods.contains(.command) && !mods.contains(.shift)
            if plain, count == 2 {
                model.open(item.id)
            } else {
                model.click(item.id, command: mods.contains(.command), shift: mods.contains(.shift))
            }
        }
        .contextMenu {
            Button("Åbn stort") { model.open(item.id) }
            Button(picked ? "Fjern stjerne" : "Stjernemarkér") { act { model.setPicked(model.targets, !picked) } }
            Button("Vis i Finder") { act { model.reveal() } }
            Button("Åbn i Preview") { act { model.openInPreview() } }
            Button("Brug som reference") { Ghost.shared.pin(item.shot.display) }
            Divider()
            Button("Slet…") { act { model.askDelete() } }
        }
        .help(item.shot.display.deletingLastPathComponent().lastPathComponent + " / " + item.shot.id)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.shot.id)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var star: some View {
        Button { model.setPicked([item.shot], !picked) } label: {
            Image(systemName: picked ? "star.fill" : "star")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(picked ? .yellow : .white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.black.opacity(0.55)))
                .padding(7)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(picked ? "Fjern stjerne" : "Stjernemarkér")
        .accessibilityLabel(picked ? "Fjern stjerne" : "Stjernemarkér")
    }

    /// A menu on a picture outside the selection acts on that picture alone.
    private func act(_ action: () -> Void) {
        if !model.selected.contains(item.id) { model.click(item.id) }
        action()
    }
}

// MARK: - Large picture

private struct LibraryLarge: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var store: PhotoStore
    let item: LibraryItem
    let index: Int

    var body: some View {
        let picked = store.picked.contains(item.shot.display)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { model.closeLarge() } label: { Label("Tilbage til oversigten", systemImage: "chevron.left") }
                    .help("Genvej: Esc")
                Button { model.step(-1) } label: { Image(systemName: "arrow.left") }
                    .disabled(index == 0).help("Nyere billede (←)").accessibilityLabel("Nyere billede")
                Button { model.step(1) } label: { Image(systemName: "arrow.right") }
                    .disabled(index == model.items.count - 1).help("Ældre billede (→)").accessibilityLabel("Ældre billede")
                Text(item.shot.id + (item.badge.map { "  ·  " + $0 } ?? "")).foregroundColor(.white).truncationMode(.middle)
                Text("\(index + 1) af \(model.items.count)").foregroundColor(.white.opacity(0.7)).layoutPriority(1)
                Spacer()
                Button { model.togglePick() } label: {
                    Label(picked ? "Stjernemarkeret" : "Stjernemarkér", systemImage: picked ? "star.fill" : "star")
                        .foregroundColor(picked ? .yellow : .white)
                }
                .help(picked ? "Fjern stjerne (U)" : "Stjernemarkér (U)")
                LooksButton()
                GhostPinButton(url: item.shot.display)
                Button("Vis i Finder") { model.reveal() }
                Button("Åbn i Preview") { model.openInPreview() }
                Button { model.askDelete() } label: { Label("Slet…", systemImage: "trash") }
            }
            .lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Color(white: 0.13))
            ZStack {
                Color.black
                if let image = model.largeImage {
                    ZoomStage(image: image, url: item.shot.display)
                }
                if model.largeFailed {
                    Text("Billedet kan ikke vises.").foregroundColor(.white).padding(8).background(Color.black.opacity(0.6))
                } else if !model.largeReady {
                    ProgressView()
                }
            }
            .clipped()
            LookStrip().background(Color(white: 0.13))
        }
        .contentShape(Rectangle())
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Keyboard

/// Sees the window's keys and clicks while the page is open. Dialogs are windows of their own, so they keep their keys.
private struct LibraryKeys: NSViewRepresentable {
    let model: LibraryModel
    let close: () -> Void

    func makeNSView(context: Context) -> Catcher { Catcher() }

    func updateNSView(_ view: Catcher, context: Context) {
        view.model = model
        view.close = close
        view.attach()
    }

    final class Catcher: NSView {
        var model: LibraryModel?
        var close: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() { attach() }

        func attach() {
            if let window {
                model?.window = window
                if monitor == nil {
                    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseUp]) { [weak self] in
                        self?.use($0) == true ? nil : $0
                    }
                }
            } else {
                detach()
            }
        }

        private func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func use(_ event: NSEvent) -> Bool {
            guard let window, let model, event.window === window, window.attachedSheet == nil else { return false }
            if event.type == .leftMouseUp {
                model.mouseUp = event
                return false
            }
            guard !(window.firstResponder is NSText) else { return false }
            return model.key(event.keyCode, characters: event.charactersIgnoringModifiers,
                             modifiers: event.modifierFlags, isRepeat: event.isARepeat, close: close)
        }

        deinit { detach() }
    }
}
