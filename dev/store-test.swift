// Tests PhotoStore.swift with throwaway files in a temp folder. No camera, no app. Run from the project folder:
// T=$(mktemp -d) && (echo "import Foundation"; sed -n '/^struct Shot:/,/^}/p' A7Tether.swift) > $T/Shot.swift && xcrun swiftc -swift-version 5 -parse-as-library PhotoStore.swift dev/store-test.swift $T/Shot.swift -o $T/test && $T/test; rm -rf "$T"
import AppKit
import Combine

// Stand-ins for the things PhotoStore uses from A7Tether.swift, which can not be built without the app.
enum Camera {
    static let rawExts: Set<String> = ["arw", "dng", "cr2", "cr3", "crw", "nef", "nrw", "raf", "orf", "rw2", "pef", "srw",
                                       "3fr", "iiq", "x3f", "erf", "mrw"]
    static let imageExts: Set<String> = rawExts.union(["jpg", "jpeg", "heic", "tif", "tiff", "png"])
    static func today() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }
}
let fm = FileManager.default
let photoRootFolder = fm.temporaryDirectory.appendingPathComponent("a7store-unused", isDirectory: true)
let prefs = UserDefaults.standard
/// Where every file these tests put in the Trash ended up, so exactly those can be removed again.
var binned: [URL] = []
let binnedLock = NSLock()
func bin(_ url: URL) throws {
    var place: NSURL?
    try fm.trashItem(at: url, resultingItemURL: &place)
    binnedLock.withLock { if let place { binned.append(place as URL) } }
}

var failures = 0, checks = 0
func check(_ ok: Bool, _ what: String) {
    checks += 1
    if !ok { failures += 1 }
    print(ok ? "ok    \(what)" : "FAIL  \(what)")
}
func spin(_ what: String = "wait", until ready: () -> Bool) {
    let end = Date().addingTimeInterval(20)
    while !ready() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }
    if !ready() { check(false, "timed out: \(what)") }
}
func pause(_ seconds: Double) { let end = Date().addingTimeInterval(seconds); spin { Date() >= end } }
func tags(_ url: URL) -> [String] {
    (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []
}

extension PhotoStore {
    func load() { var done = false; reload { done = true }; spin("reload") { done } }
    /// Runs until all waiting tag, copy and Trash work is done.
    func settle() { var done = false; trash([]) { _ in done = true }; spin("settle") { done } }
    var names: [String] { folders.map(\.name) }
    func refuses(_ what: String, _ work: (PhotoStore) throws -> Void) {
        let before = names, active = activeFolder
        do { try work(self); check(false, "refused: \(what)") } catch {
            check(error is PhotoStoreError && names == before && activeFolder == active, "refused: \(what) (\(error.localizedDescription))")
        }
    }
}

@main struct StoreTest {
    static let base = fm.temporaryDirectory.appendingPathComponent("a7store-test-\(UUID().uuidString)", isDirectory: true)
    /// A full path, so the settings file lies in the temp folder and goes away with it.
    static let suite = base.appendingPathComponent("settings").path
    static let defaults = UserDefaults(suiteName: suite)!
    static var rootCount = 0

    static func newRoot() -> URL {
        rootCount += 1
        let url = base.appendingPathComponent("root\(rootCount)", isDirectory: true)
        try! fm.createDirectory(at: url, withIntermediateDirectories: true)
        defaults.removePersistentDomain(forName: suite)
        return url
    }
    static func put(_ root: URL, _ folder: String, _ files: String...) {
        let dir = root.appendingPathComponent(folder, isDirectory: true)
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in files { try! Data("x".utf8).write(to: dir.appendingPathComponent(f)) }
    }
    static func onDisk(_ root: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).sorted() }

    static func main() {
        reading(); days(); renaming(); picks(); overlap(); trash(); speed()
        looks()
        stars(); starsMoving(); starsTrash(); starsFailing()
        emptyBin()
        defaults.removePersistentDomain(forName: suite)
        try? fm.removeItem(at: base)
        print("\(checks - failures) of \(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }

    /// Copies saved with a look: apart from the pictures, but with stars, renames and deletion like them.
    static func looks() {
        let root = newRoot()
        put(root, "Sko", "A7_1.arw", "A7_1.jpg", "A7_2.jpg")
        put(root, "Sko/Med look", "A7_1 kodak 60.jpg", "A7_2 kodak 60.jpg")
        let store = PhotoStore(root: root, defaults: defaults)
        store.moveToTrash = bin
        store.load()
        let key = PhotoStore.lookKey("Sko")
        check(store.shots(in: "Sko").count == 2 && store.shots(in: nil).count == 2 && !store.names.contains("Med look"), "looks: not among the pictures")
        check(store.shots(in: key).count == 2 && store.shots(in: PhotoStore.lookKey(nil)).count == 2, "looks: listed on their own")
        let copy = store.shots(in: key)[0]
        store.setPicked([copy], true); store.settle()
        check(onDisk(root.appendingPathComponent("Sko/Stjernemarkerede")) == ["A7_2 kodak 60.jpg"], "looks: starred copy goes to Stjernemarkerede")
        store.load()
        check(store.picked == [copy.display], "looks: star survives a reload")
        _ = try? store.renameFolder("Sko", to: "Støvler")
        let moved = store.shots(in: PhotoStore.lookKey("Støvler"))
        check(moved.count == 2 && moved.allSatisfy { fm.fileExists(atPath: $0.display.path) } && store.picked == [moved[0].display], "looks: follow a rename at once")
        check(store.shots(in: key).isEmpty, "looks: old name is empty")
        store.trash([moved[0]]) { _ in }; store.settle()
        check(onDisk(root.appendingPathComponent("Støvler/Med look")) == ["A7_1 kodak 60.jpg"], "looks: copy trashed after the rename")
        check(onDisk(root.appendingPathComponent("Støvler")).filter { $0.hasPrefix("A7") } == ["A7_1.arw", "A7_1.jpg", "A7_2.jpg"], "looks: originals untouched")
        check(!fm.fileExists(atPath: root.path + "/Støvler/Stjernemarkerede"), "looks: its starred copy is gone too")
        check(store.shots(in: PhotoStore.lookKey("Støvler")).count == 1, "looks: list is right after deleting")
    }

    static func reading() {
        do {   // pictures from before the rename (A7_) and after it (OT_) list together, newest first
            let mixed = newRoot()
            put(mixed, "Blandet", "A7_20261218-120000.arw", "A7_20261218-120000.jpg", "OT_20261219-090000.jpg")
            let st = PhotoStore(root: mixed, defaults: defaults); st.load()
            check(st.shots(in: "Blandet").map(\.id) == ["OT_20261219-090000", "A7_20261218-120000"], "A7_ and OT_ pictures together, newest first: \(st.shots(in: "Blandet").map(\.id))")
        }
        let root = newRoot()
        put(root, "Gammel", "A7_20261215-100000.jpg")
        pause(0.02)
        put(root, "Ny", "A7_20261216-113211.arw", "A7_20261216-113211.jpg", "A7_20261216-113211-2.arw",
            "A7_20261216-113211-10.arw", ".skjult.jpg", "noter.txt")
        put(root, ".fra-kamera", "x.jpg")
        put(root, "Ny/inde", "y.jpg")
        let store = PhotoStore(root: root, defaults: defaults)
        check(store.names == [Camera.today()] && store.folders[0].count == 0, "active folder listed before any reload")
        store.load()
        check(store.names == [Camera.today(), "Ny", "Gammel"], "folder order, hidden and nested ignored: \(store.names)")
        check(store.shots(in: "Ny").map(\.id) == ["A7_20261216-113211-10", "A7_20261216-113211-2", "A7_20261216-113211"], "shots newest first")
        let pair = store.shots(in: "Ny").last!
        check(pair.files.count == 2 && pair.hasRaw && pair.hasJpeg && store.folders[1].count == 3, "RAW+JPEG is one shot")
        check(store.shots(in: nil).count == 4 && store.shots(in: nil).last?.id == "A7_20261215-100000", "all folders together")
        check(!onDisk(root).contains(Camera.today()), "reading creates nothing on disk")

        var order: [Int] = []
        for i in 0..<5 { store.reload { order.append(i) } }
        put(root, "Ny", "A7_20261216-120000.jpg")
        store.reload { order.append(store.shots(in: "Ny").count == 4 ? 99 : -1) }
        spin("callbacks") { order.count == 6 }
        check(order == [0, 1, 2, 3, 4, 99], "overlapping reloads all call back, last one sees the new file")

        // The same file reached through /private must give the same URL.
        let other = PhotoStore(root: URL(fileURLWithPath: root.resolvingSymlinksInPath().path + "/"), defaults: defaults)
        other.load()
        let long = PhotoStore(root: URL(fileURLWithPath: "/private" + root.path), defaults: defaults)
        long.load()
        check(Set(other.shots(in: nil).map(\.display)) == Set(store.shots(in: nil).map(\.display)), "trailing slash gives same URLs")
        check(long.shots(in: nil).count == 5, "root given as /private also reads")
        let saved = store.withActiveFolder { dir -> URL in
            let u = dir.appendingPathComponent("A7_20261216-130000.jpg"); try! Data().write(to: u); return u
        }
        store.load()
        check(store.shots(in: store.activeFolder).first?.display == saved, "URL from withActiveFolder equals Shot.display")
    }

    static func days() {
        let root = newRoot(), today = Camera.today()
        defaults.set("Kunde A", forKey: "activeFolder")
        defaults.set("2001-01-01", forKey: "activeFolderDay")
        check(PhotoStore(root: root, defaults: defaults).activeFolder == today, "yesterday's choice is dropped at start")
        defaults.set(today, forKey: "activeFolderDay")
        let store = PhotoStore(root: root, defaults: defaults)
        check(store.activeFolder == "Kunde A" && store.names == ["Kunde A"], "today's choice survives a restart")

        store.today = { "2099-01-02" }
        check(store.withActiveFolder { $0.lastPathComponent } == "Kunde A", "chosen folder stays past midnight")
        store.setActive("2099-01-02")
        store.today = { "2099-01-03" }
        check(store.activeFolder == "2099-01-02", "no switch at midnight by itself")
        var name = ""
        DispatchQueue.global().async { let n = store.withActiveFolder { $0.lastPathComponent }; DispatchQueue.main.async { name = n } }
        spin("rollover") { name != "" }
        check(name == "2099-01-03" && onDisk(root).contains(name), "date folder follows the new day when a picture is saved")
        spin("published") { store.activeFolder == "2099-01-03" }
        check(store.names.contains("2099-01-03") && defaults.string(forKey: "activeFolderDay") == "2099-01-03", "new day published and stored")
        store.setActive("2099-01-02")
        check(store.withActiveFolder { $0.lastPathComponent } == "2099-01-02", "an older date folder chosen on purpose stays")
    }

    static func renaming() {
        let root = newRoot(), today = Camera.today()
        put(root, "Alfa", "A7_1.jpg")
        put(root, "Beta", "A7_2.jpg", "A7_2.arw")
        let store = PhotoStore(root: root, defaults: defaults)
        store.load()

        // Not on disk yet
        check((try? store.renameFolder(today, to: "  Kunde Øst å ")) == "Kunde Øst å", "rename of empty active folder, trimmed")
        check(store.activeFolder == "Kunde Øst å" && store.names.contains("Kunde Øst å") && !store.names.contains(today), "new name is active and listed")
        check(onDisk(root) == ["Alfa", "Beta"], "still nothing made on disk")
        store.refuses("name of the active folder that is not on disk") { try $0.renameFolder("Alfa", to: "kunde øst Å") }
        let saved = store.withActiveFolder { dir -> URL in
            let u = dir.appendingPathComponent("A7_3.jpg"); try! Data().write(to: u); return u
        }
        store.load()
        check(store.shots(in: "Kunde Øst å").first?.display == saved, "Danish letters: saved URL equals Shot.display")

        // Active, on disk
        let count = store.shots(in: nil).count
        try! store.renameFolder("Kunde Øst å", to: "Kunde Vest")
        check(store.activeFolder == "Kunde Vest" && PhotoStore(root: root, defaults: defaults).activeFolder == "Kunde Vest", "renamed active folder stays active, also after restart")
        check(store.shots(in: "Kunde Vest").allSatisfy { fm.fileExists(atPath: $0.display.path) } && store.shots(in: "Kunde Vest").count == 1
              && store.shots(in: "Kunde Øst å").isEmpty && store.shots(in: nil).count == count, "shots have new URLs at once")

        // Not active
        try! store.renameFolder("Beta", to: "Gamma")
        check(store.activeFolder == "Kunde Vest" && store.shots(in: "Gamma").first?.files.count == 2 && !store.names.contains("Beta")
              && store.folders.first { $0.name == "Gamma" }?.count == 1, "rename of another folder leaves active alone")
        check(store.shots(in: nil).flatMap(\.files).allSatisfy { fm.fileExists(atPath: $0.path) }, "all URLs point at real files")

        // Case only
        try! store.renameFolder("Gamma", to: "GAMMA")
        check(onDisk(root).contains("GAMMA") && !onDisk(root).contains("Gamma") && store.names.contains("GAMMA")
              && store.shots(in: "GAMMA").count == 1, "letter case only")
        let before = (store.names, store.shots(in: nil).map(\.display))
        store.load()
        check(store.names == before.0 && store.shots(in: nil).map(\.display) == before.1, "memory matches the disk after a reload")

        // Refused
        for (what, name) in [("empty", "   "), ("dot", ".skjult"), ("slash", "a/b"), ("colon", "a:b"), ("101 characters", String(repeating: "a", count: 101)),
                             ("existing", "Alfa"), ("existing, other case", "ALFA")] {
            store.refuses("create, \(what)") { try $0.createFolder(name) }
            store.refuses("rename, \(what)") { try $0.renameFolder("GAMMA", to: name) }
        }
        store.refuses("unknown folder") { try $0.renameFolder("Findes ikke", to: "X") }
        try! fm.createDirectory(at: root.appendingPathComponent("Tom"), withIntermediateDirectories: true)
        store.refuses("empty folder the store has not seen yet") { try $0.renameFolder("GAMMA", to: "Tom") }
        check(store.shots(in: "GAMMA").first.map { fm.fileExists(atPath: $0.display.path) } == true, "nothing was merged or overwritten")

        check((try? store.createFolder(" Ny shoot ")) == "Ny shoot" && store.activeFolder == "Ny shoot"
              && onDisk(root).contains("Ny shoot") && store.names.first == "Ny shoot", "create makes it on disk, active and first")
        store.setActive("alfa")
        check(store.activeFolder == "Alfa" && store.names.contains("Ny shoot"), "setActive uses the spelling on disk")
        store.setActive("../x")
        check(store.activeFolder == "Alfa", "setActive ignores invalid names")
    }

    static func picks() {
        let root = newRoot()
        put(root, "Sæt", "A7_1.arw", "A7_1.jpg", "A7_2.arw", "A7_3.jpg")
        let raw = root.appendingPathComponent("Sæt/A7_2.arw")
        let coloured = ["Kunde\n4", "Rød\n6"]
        let plist = try! PropertyListSerialization.data(fromPropertyList: coloured, format: .binary, options: 0)
        _ = plist.withUnsafeBytes { setxattr(raw.path, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, plist.count, 0, 0) }
        let store = recording(root)
        store.load()
        let wanted = store.shots(in: "Sæt").filter { $0.id != "A7_3" }
        store.reload()               // already running when the pick is made
        store.setPicked(wanted, true)
        check(store.picked == Set(wanted.map(\.display)), "picked at once")
        store.load()
        check(store.picked == Set(wanted.map(\.display)), "a running reload does not undo it")
        try! store.renameFolder("Sæt", to: "Sæt 2")
        let moved = Set(store.shots(in: "Sæt 2").filter { $0.id != "A7_3" }.map(\.display))
        check(store.picked == moved && moved.count == 2, "picks follow a rename")
        store.settle(); store.load(); store.load()
        check(store.picked == moved, "picks survive reload")
        check(store.shots(in: "Sæt 2").filter { $0.id != "A7_3" }.flatMap(\.files).allSatisfy { tags($0).contains("Udvalgt") }, "tag on RAW and JPEG")
        check(Set(tags(root.appendingPathComponent("Sæt 2/A7_2.arw"))) == ["Kunde", "Rød", "Udvalgt"], "other tags kept")
        let fresh = PhotoStore(root: root, defaults: defaults)
        fresh.load()
        check(fresh.picked == moved, "picks are there after a restart")
        for i in 0..<21 { store.setPicked(store.shots(in: nil), i % 2 == 0) }
        for _ in 0..<3 { store.reload() }
        // Renaming with tag writes still waiting must not lose any.
        try! store.renameFolder("Sæt 2", to: "Sæt 3")
        check(store.picked.count == 3, "fast toggling ends on the last choice")
        store.settle(); store.load(); store.load()
        check(store.picked == Set(store.shots(in: "Sæt 3").map(\.display)) && store.picked.count == 3, "and so does the disk, through a rename")
        store.setPicked(store.shots(in: nil), false)
        check(store.picked.isEmpty, "unpicked at once")
        store.settle(); store.load(); store.load()   // not a fixed pause: a slow Mac may still be writing
        check(store.picked.isEmpty && Set(tags(root.appendingPathComponent("Sæt 3/A7_2.arw"))) == ["Kunde", "Rød"], "only our tag is removed")
        var bytes = [UInt8](repeating: 0, count: 4096)
        let size = getxattr(root.appendingPathComponent("Sæt 3/A7_2.arw").path, "com.apple.metadata:_kMDItemUserTags", &bytes, 4096, 0, 0)
        let left = try? PropertyListSerialization.propertyList(from: Data(bytes[0..<max(size, 0)]), format: nil) as? [String]
        check(left == coloured, "other tags keep their colour: \(left ?? [])")
    }

    static func overlap() {
        let root = newRoot()
        let store = PhotoStore(root: root, defaults: defaults)
        try! store.createFolder("Shoot")
        let inside = DispatchSemaphore(value: 0)
        var ended = Date.distantFuture, savedOK = false
        DispatchQueue(label: "fake camera").async {
            store.withActiveFolder { dir in
                inside.signal()
                usleep(300_000)
                savedOK = (try? Data("x".utf8).write(to: dir.appendingPathComponent("A7_9.jpg"))) != nil
                ended = Date()
            }
        }
        inside.wait()
        try! store.renameFolder("Shoot", to: "Shoot 2")
        check(Date() >= ended && savedOK, "rename waited until the picture was saved")
        check(onDisk(root) == ["Shoot 2"] && store.withActiveFolder { $0.lastPathComponent } == "Shoot 2", "next picture goes to the new name")
        store.load()
        check(store.shots(in: "Shoot 2").count == 1, "picture is in the renamed folder")

        // Many saves while renaming back and forth: no file lost, no stray folder.
        var finished = false
        DispatchQueue(label: "fake camera 2").async {
            for i in 0..<200 {
                store.withActiveFolder { _ = try? Data("x".utf8).write(to: $0.appendingPathComponent("B_\(i).jpg")) }
                usleep(500)
            }
            DispatchQueue.main.async { finished = true }
        }
        var renames = 0
        spin("stress") {
            if !finished { renames += 1; _ = try? store.renameFolder(store.activeFolder, to: "Navn \(renames)") }
            return finished
        }
        store.load()
        check(onDisk(root).count == 1 && store.shots(in: store.activeFolder).count == 201, "200 saves during \(renames) renames, all in one folder")
    }

    static func trash() {
        let root = newRoot(), mark = "A7STORETEST-" + UUID().uuidString
        put(root, "Slet", mark + "-1.arw", mark + "-1.jpg", mark + "-2.jpg", mark + "-3.jpg")
        let store = recording(root)
        store.load()
        let all = store.shots(in: "Slet")
        store.setPicked(all, true)
        pause(0.2)
        let ghost = root.appendingPathComponent("Slet/\(mark)-3.jpg")
        try! fm.removeItem(at: ghost)      // vanished behind our back, so it can not be moved
        var failed: [URL]?, onMain = false
        store.reload()
        store.trash(all.filter { !$0.id.hasSuffix("-2") }) { failed = $0; onMain = Thread.isMainThread }
        try! store.renameFolder("Slet", to: "Slettet")
        spin("trash") { failed != nil }
        check(onMain && failed?.map(\.lastPathComponent) == [ghost.lastPathComponent], "failed files are reported on main")
        store.load()
        check(store.shots(in: nil).map(\.id) == [mark + "-2"] && store.folders.first { $0.name == "Slettet" }?.count == 1, "lists updated")
        check(store.picked == Set(store.shots(in: nil).map(\.display)), "picks of trashed shots are gone")
        let names = binned.map(\.lastPathComponent).filter { $0.hasPrefix(mark) }
        check(names.contains(mark + "-1.arw") && names.contains(mark + "-1.jpg") && names.count == 5, "in the Trash: 2 pictures and 3 copies")
    }

    static func speed() {
        let root = newRoot()
        for i in 0..<2000 {
            let folder = "Shoot \(i % 10)"
            put(root, folder, String(format: "A7_20261216-%06d.arw", i), String(format: "A7_20261216-%06d.jpg", i))
        }
        let store = recording(root)
        func ms(_ work: () -> Void) -> Int { let t = Date(); work(); return Int(Date().timeIntervalSince(t) * 1000) }
        let first = ms { store.load() }
        let pick = ms { store.setPicked(store.shots(in: nil), true) }
        let rename = ms { try! store.renameFolder("Shoot 3", to: "Omdøbt") }
        let written = ms { spin("tags") { tags(store.shots(in: nil).last!.files[0]).contains("Udvalgt") && tags(store.shots(in: nil).last!.files[1]).contains("Udvalgt") } }
        let again = ms { store.load() }
        check(store.shots(in: nil).count == 2000 && store.picked.count == 2000, "2000 shots, all picked, one folder renamed meanwhile")
        print("      ms: reload \(first), setPicked on main \(pick), rename on main \(rename), tags written in background \(written), reload with tags \(again)")
        check(first < 1500 && pick < 100 && rename < 200, "fast enough")
        let copied = ms { store.settle() }
        check((0..<10).allSatisfy { copies(root, $0 == 3 ? "Omdøbt" : "Shoot \($0)").count == 400 }, "4000 copies made, \(copied) ms more")
    }

    // MARK: Copies in "Stjernemarkerede"

    static func recording(_ root: URL) -> PhotoStore {
        let store = PhotoStore(root: root, defaults: defaults)
        store.moveToTrash = bin
        return store
    }
    static func copies(_ root: URL, _ folder: String) -> [String] { onDisk(root.appendingPathComponent(folder + "/Stjernemarkerede")) }
    static func text(_ root: URL, _ path: String) -> String? { try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    static func write(_ text: String, _ root: URL, _ path: String) { try! Data(text.utf8).write(to: root.appendingPathComponent(path)) }
    static func emptyBin() {
        let odd = binned.filter { !$0.path.contains("/.Trash") }
        for file in binned where !odd.contains(file) { try? fm.removeItem(at: file) }
        check(odd.isEmpty && !binned.contains { fm.fileExists(atPath: $0.path) }, "\(binned.count) test files removed from the Trash again")
    }
    /// Where the first byte lies on the disk. Two files with the same answer share their data.
    static func diskPlace(_ url: URL) -> off_t? {
        let fd = open(url.path, O_RDONLY)
        defer { close(fd) }
        var info = log2phys()
        return fcntl(fd, F_LOG2PHYS, &info) == 0 ? info.l2p_devoffset : nil
    }

    static func stars() {
        let root = newRoot()
        put(root, "Sæt", "A7_1.arw", "A7_1.jpg", "A7_2.jpg", "A7_3.jpg")
        let raw = root.appendingPathComponent("Sæt/A7_1.arw")
        try! Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: raw)
        let fd = open(raw.path, O_RDWR); _ = fcntl(fd, F_FULLFSYNC); close(fd)
        let store = recording(root)
        store.load()
        let before = (store.folders, store.shots(in: nil).map(\.files))
        let one = store.shots(in: "Sæt").filter { $0.id == "A7_1" }, all = store.shots(in: "Sæt")
        check(!fm.fileExists(atPath: root.path + "/Sæt/Stjernemarkerede"), "no subfolder before the first star")
        store.setPicked(one, true); store.settle()
        check(copies(root, "Sæt") == ["A7_1.arw", "A7_1.jpg"], "star copies RAW and JPEG, nothing hidden left: \(copies(root, "Sæt"))")
        let copy = root.appendingPathComponent("Sæt/Stjernemarkerede/A7_1.arw")
        check(fm.contentsEqual(atPath: raw.path, andPath: copy.path) && fm.fileExists(atPath: raw.path), "copy is identical, original stays")
        let place = diskPlace(raw)
        check(place != nil && place == diskPlace(copy), "copy is a clone (same place on the disk)")
        store.load()
        check(store.folders == before.0 && store.shots(in: nil).map(\.files) == before.1, "subfolder is not a folder, copies are not shots")

        write("redigeret", root, "Sæt/Stjernemarkerede/A7_1.jpg")
        store.setPicked(all, true); store.settle()
        check(text(root, "Sæt/Stjernemarkerede/A7_1.jpg") == "redigeret" && copies(root, "Sæt").count == 4, "existing copy is not overwritten, the others are added")
        write("eksport", root, "Sæt/Stjernemarkerede/A7_1.psd")
        let inBin = binned.count
        store.setPicked(all, false); store.settle()
        check(copies(root, "Sæt") == ["A7_1.psd"] && binned.count == inBin + 4, "unstar moves only the copies to the Trash")
        check(binned.suffix(4).contains { (try? String(contentsOf: $0, encoding: .utf8)) == "redigeret" }, "the edited copy can be found in the Trash")
        check(all.flatMap(\.files).allSatisfy { fm.fileExists(atPath: $0.path) }, "originals stay")
        store.setPicked(all, false); store.settle()
        check(store.problem == nil, "unstar without copies is no problem")
        try! fm.removeItem(at: root.appendingPathComponent("Sæt/Stjernemarkerede/A7_1.psd"))
        store.setPicked(all, true); store.settle()
        write("x", root, "Sæt/Stjernemarkerede/.DS_Store")
        store.setPicked(one, false); store.settle()
        check(copies(root, "Sæt") == [".DS_Store", "A7_2.jpg", "A7_3.jpg"], "subfolder stays while it has copies")
        store.setPicked(all, false); store.settle()
        check(!fm.fileExists(atPath: root.path + "/Sæt/Stjernemarkerede"), "subfolder goes with the last copy, .DS_Store ignored")

        for on in [true, false, true] { store.setPicked(all, on) }
        store.settle()
        check(copies(root, "Sæt").count == 4 && store.picked.count == 3, "on, off, on ends on")
        for i in 0..<8 { store.setPicked(all, i % 2 == 0) }
        store.settle()
        check(!fm.fileExists(atPath: root.path + "/Sæt/Stjernemarkerede") && store.picked.isEmpty, "many quick changes end off")
        write("halv", root, "Sæt/A7_4.jpg")
        chflags(root.path + "/Sæt/A7_4.jpg", UInt32(UF_IMMUTABLE))
        store.load()
        store.setPicked(store.shots(in: "Sæt").filter { $0.id == "A7_4" }, true); store.settle()
        chflags(root.path + "/Sæt/A7_4.jpg", 0)
        check(copies(root, "Sæt") == ["A7_4.jpg"], "a locked picture is copied too")

        // A normal folder with the same name.
        check((try? store.createFolder("Stjernemarkerede")) == "Stjernemarkerede", "a folder may have the name itself")
        put(root, "Stjernemarkerede", "B_1.jpg")
        store.load()
        store.setPicked(store.shots(in: "Stjernemarkerede"), true); store.settle(); store.load()
        check(copies(root, "Stjernemarkerede") == ["B_1.jpg"] && store.shots(in: "Stjernemarkerede").count == 1, "and works like any other")
    }

    static func starsMoving() {
        let root = newRoot()
        for i in 0..<400 { put(root, "Bryllup", "A7_\(i).arw", "A7_\(i).jpg") }
        let store = recording(root)
        store.load()
        store.setPicked(store.shots(in: nil), true)
        let path = root.path + "/Bryllup/Stjernemarkerede"
        spin("first copies") { ((try? fm.contentsOfDirectory(atPath: path)) ?? []).count > 20 }
        let soFar = copies(root, "Bryllup").count
        try! store.renameFolder("Bryllup", to: "Bryllup 2")
        for i in 3..<30 { try! store.renameFolder("Bryllup \(i - 1)", to: "Bryllup \(i)"); usleep(1500) }
        try! store.createFolder("Bryllup")
        store.settle()
        check(soFar < 800 && copies(root, "Bryllup 29").count == 800, "renamed 28 times with \(soFar) of 800 copies made, all end in the last folder")
        check(onDisk(root) == ["Bryllup", "Bryllup 29"] && onDisk(root.appendingPathComponent("Bryllup")).isEmpty, "old folder is not made again")
        check(store.problem == nil, "no problem reported")
        store.load()
        check(store.picked.count == 400 && store.shots(in: nil).count == 400, "all stars kept")

        // Renamed before any of the work has started.
        store.setPicked(Array(store.shots(in: nil).dropFirst(5)), false)
        try! store.renameFolder("Bryllup 29", to: "Færdig")
        store.settle()
        check(copies(root, "Færdig").count == 10 && onDisk(root) == ["Bryllup", "Færdig"], "unstar follows a rename too")
        store.setPicked(store.shots(in: nil), false)
        try! store.renameFolder("Færdig", to: "Slut")
        store.settle()
        check(!fm.fileExists(atPath: root.path + "/Slut/Stjernemarkerede") && store.problem == nil, "and removes the empty subfolder there")
    }

    static func starsTrash() {
        let root = newRoot()
        put(root, "Slet", "A7_1.arw", "A7_1.jpg", "A7_2.jpg", "A7_3.jpg", "A7_4.jpg")
        let store = recording(root)
        store.load()
        func shot(_ id: String) -> [Shot] { store.shots(in: "Slet").filter { $0.id == id } }
        func trashNow(_ shots: [Shot]) -> [URL] {
            var failed: [URL]?
            store.trash(shots) { failed = $0 }
            spin("trash") { failed != nil }
            return failed ?? []
        }
        store.setPicked(shot("A7_1") + shot("A7_2") + shot("A7_3"), true)   // copies still waiting
        check(trashNow(shot("A7_1")).isEmpty && copies(root, "Slet") == ["A7_2.jpg", "A7_3.jpg"], "trash takes the copies along, also right after the star")
        check(trashNow(shot("A7_4")).isEmpty, "a missing copy is not a failure")
        store.moveToTrash = { if $0.path.contains("Stjernemarkerede") { throw CocoaError(.fileWriteNoPermission) }; try bin($0) }
        let failed = trashNow(shot("A7_2"))
        check(failed.map(\.path) == [root.path + "/Slet/Stjernemarkerede/A7_2.jpg"] && shot("A7_2").isEmpty, "a copy that stays counts as failed")
        store.moveToTrash = { _ in throw CocoaError(.fileWriteNoPermission) }
        check(trashNow(shot("A7_3")).count == 1 && copies(root, "Slet").contains("A7_3.jpg"), "a picture that stays keeps its copy")
        store.moveToTrash = bin
        _ = trashNow(shot("A7_3"))
        check(copies(root, "Slet") == ["A7_2.jpg"], "only the stuck copy is left")
    }

    static func starsFailing() {
        let root = newRoot(), inner = root.path + "/Låst/Stjernemarkerede"
        put(root, "Låst", "A7_1.arw", "A7_1.jpg")
        let store = recording(root)
        store.load()
        let all = store.shots(in: nil)
        var messages: [String] = [], onMain = true
        let watch = store.$problem.sink { if let m = $0 { messages.append(m); onMain = onMain && Thread.isMainThread } }
        defer { watch.cancel() }
        chmod(root.path + "/Låst", 0o555)
        store.setPicked(all, true); store.settle()
        check(messages.count == 1 && onMain && store.problem?.contains("2 filer kunne ikke kopieres") == true, "read-only folder: \(messages)")
        check(store.picked.count == 1 && onDisk(root.appendingPathComponent("Låst")) == ["A7_1.arw", "A7_1.jpg"], "star kept, nothing left behind")
        store.load(); store.load()
        check(store.picked.count == 1, "star still there after a reload")
        chmod(root.path + "/Låst", 0o755)

        put(root, "Låst/Stjernemarkerede", "egen.txt")
        chmod(inner, 0o555)
        store.problem = nil
        store.setPicked(all, true); store.settle()
        check(store.problem != nil && copies(root, "Låst") == ["egen.txt"], "read-only subfolder: message, no partial files")
        chmod(inner, 0o755)
        store.problem = nil
        store.setPicked(all, true); store.settle()
        check(store.problem == nil && copies(root, "Låst").count == 3, "works again when the folder can be written")
        store.moveToTrash = { _ in throw CocoaError(.fileWriteNoPermission) }
        store.setPicked(all, false); store.settle()
        check(store.problem?.contains("Papirkurven") == true && copies(root, "Låst").count == 3, "copy that can not be trashed: \(store.problem ?? "")")
        check(!messages.contains { $0.contains("\u{2013}") || $0.contains("\u{2014}") }, "no long dashes")
    }
}
