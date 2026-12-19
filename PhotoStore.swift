// Folders, picks and deletion of the pictures on disk. No camera code and no views here.
import AppKit
import Combine

struct PhotoFolder: Identifiable, Equatable {
    let name: String      // folder name on disk, directly inside the photo root
    let count: Int        // number of shots (RAW+JPEG of one shot counts as 1)
    let created: Date
    var id: String { name }
}

/// Use from the main thread unless a member says otherwise.
final class PhotoStore: ObservableObject {
    static let shared = PhotoStore(root: photoRootFolder, defaults: prefs)
    static let pickTag = "Udvalgt"
    /// Subfolder next to the pictures with a copy of every starred one.
    static let starFolder = "Stjernemarkerede"
    /// Copies saved with a look lie in this folder inside the folder of the original. They are kept apart from
    /// the pictures themselves: never in `shotsByFolder`, the counts or "all pictures".
    static let lookFolder = "Med look"
    /// For `shots(in:)`: the copies with a look from one folder, or from all (nil). Never a real folder name.
    static func lookKey(_ folder: String?) -> String { (folder ?? "") + "/" + lookFolder }
    static func isLook(_ url: URL?) -> Bool { url?.deletingLastPathComponent().lastPathComponent == lookFolder }

    /// Newest first. Always contains the active folder, also when it is not on disk yet.
    @Published private(set) var folders: [PhotoFolder] = []
    /// Every shot, newest first, grouped by folder name.
    @Published private(set) var shotsByFolder: [String: [Shot]] = [:]
    /// Copies saved with a look, by the name of the folder they belong to. Only folders that have any.
    @Published private(set) var looksByFolder: [String: [Shot]] = [:]
    /// The folder new pictures are saved in.
    @Published private(set) var activeFolder = ""
    /// `display` URLs of shots marked as picks ("Udvalgt").
    @Published private(set) var picked: Set<URL> = []
    /// Danish message when a copy in "Stjernemarkerede" could not be made or removed. The view sets it back to nil.
    @Published var problem: String?

    let root: URL
    /// Both replaced by the test only.
    var today: () -> String = { Camera.today() }
    var moveToTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    private let defaults: UserDefaults

    /// Held while a camera body or a rename runs, so the two never overlap.
    private let folderLock = NSRecursiveLock()
    /// Guards the members right below. Only ever held for an instant, and taken after `folderLock`.
    private let stateLock = NSLock()
    private var active = ""
    private var activeDay = ""
    private var activeSince = Date()
    private var renames: [(from: String, to: String)] = []

    // Main thread only.
    private var diskFolders: [PhotoFolder] = []
    private var allShots: [Shot] = []
    private var waiting: [() -> Void] = []
    private var scanWanted = false
    private var scanning = false
    private var scansStarted = 0
    /// Goes up when folders or files change here, so a scan that overlapped the change is redone.
    private var changes = 0
    private var pickEdits: [URL: PickEdit] = [:]
    private var pickCalls = 0

    private struct PickEdit { let on: Bool; let call: Int; var writtenAtScan: Int? }

    private let scanQueue = DispatchQueue(label: "photostore.scan", qos: .userInitiated)
    private let tagQueue = DispatchQueue(label: "photostore.tags", qos: .userInitiated)
    private let trashQueue = DispatchQueue(label: "photostore.trash", qos: .userInitiated)

    init(root: URL, defaults: UserDefaults = .standard) {
        self.root = URL(fileURLWithPath: root.standardizedFileURL.path, isDirectory: true)
        self.defaults = defaults
        let now = Camera.today()
        active = now
        activeDay = now
        if defaults.string(forKey: "activeFolderDay") == now,
           let stored = defaults.string(forKey: "activeFolder"), let name = try? Self.checked(stored) {
            active = name
        }
        activeFolder = active
        folders = [PhotoFolder(name: active, count: 0, created: activeSince)]
    }

    // MARK: Reading

    /// Shots of one folder, or of all folders (nil), newest first.
    func shots(in folder: String?) -> [Shot] {
        guard let folder else { return allShots }
        if folder == Self.lookKey(nil) { return looksByFolder.values.flatMap { $0 }.sorted(by: Self.newerFirst) }
        if folder.hasSuffix("/" + Self.lookFolder) { return looksByFolder[String(folder.dropLast(Self.lookFolder.count + 1))] ?? [] }
        return shotsByFolder[folder] ?? []
    }

    /// Reads the disk in the background, then updates the published values.
    func reload(then done: (() -> Void)? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.reload(then: done) }
            return
        }
        if let done { waiting.append(done) }
        scanWanted = true
        startScan()
    }

    private func startScan() {
        guard scanWanted, !scanning else { return }
        scanWanted = false
        scanning = true
        scansStarted += 1
        let number = scansStarted, before = changes, callbacks = waiting
        waiting = []
        scanQueue.async {
            let result = self.scan()
            DispatchQueue.main.async {
                self.scanning = false
                if self.changes == before {
                    self.apply(result, number: number)
                    callbacks.forEach { $0() }
                } else {
                    self.waiting = callbacks + self.waiting
                    self.scanWanted = true
                }
                self.startScan()
            }
        }
    }

    private struct Scan {
        var folders: [PhotoFolder] = []
        var shots: [String: [Shot]] = [:]
        var all: [Shot] = []
        var looks: [String: [Shot]] = [:]
        var picked: Set<URL> = []
    }

    private func scan() -> Scan {
        let fm = FileManager.default
        var result = Scan()
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
                                                options: [.skipsHiddenFiles])) ?? []
        for dir in dirs {
            autoreleasepool {
                guard let info = try? dir.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey]),
                      info.isDirectory == true else { return }
                let name = Self.normal(dir.lastPathComponent), base = url(of: name)
                func read(_ dir: URL, as base: URL) -> [Shot] {
                    var groups: [String: [URL]] = [:]
                    var tagged: Set<String> = []
                    let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                             options: [.skipsHiddenFiles])) ?? []
                    for file in files where Camera.imageExts.contains(file.pathExtension.lowercased()) {
                        let values = try? file.resourceValues(forKeys: [.isDirectoryKey, .tagNamesKey])
                        if values?.isDirectory == true { continue }
                        let own = base.appendingPathComponent(Self.normal(file.lastPathComponent), isDirectory: false)
                        let id = Shot.groupName(own)
                        groups[id, default: []].append(own)
                        if values?.tagNames?.contains(Self.pickTag) == true { tagged.insert(id) }
                    }
                    let shots = groups.map { Shot(id: $0.key, files: $0.value.sorted { $0.path < $1.path }) }
                        .sorted(by: Self.newerFirst)
                    for shot in shots where tagged.contains(shot.id) { result.picked.insert(shot.display) }
                    return shots
                }
                let shots = read(dir, as: base)
                result.shots[name] = shots
                result.all += shots
                let looks = read(dir.appendingPathComponent(Self.lookFolder, isDirectory: true),
                                 as: base.appendingPathComponent(Self.lookFolder, isDirectory: true))
                if !looks.isEmpty { result.looks[name] = looks }
                result.folders.append(PhotoFolder(name: name, count: shots.count, created: info.creationDate ?? .distantPast))
            }
        }
        result.all.sort(by: Self.newerFirst)
        return result
    }

    private func apply(_ scan: Scan, number: Int) {
        var picks = scan.picked
        if !pickEdits.isEmpty {
            // Picks made after the scan read the tags win over what it read.
            let shown = Set((scan.all + scan.looks.values.joined()).map(\.display))
            for (url, edit) in pickEdits where shown.contains(url) {
                if edit.on { picks.insert(url) } else { picks.remove(url) }
            }
            pickEdits = pickEdits.filter { ($0.value.writtenAtScan ?? number) >= number }
        }
        diskFolders = scan.folders
        allShots = scan.all
        shotsByFolder = scan.shots
        if looksByFolder.mapValues({ $0.map(\.files) }) != scan.looks.mapValues({ $0.map(\.files) }) { looksByFolder = scan.looks }
        if picked != picks { picked = picks }
        publishFolders()
    }

    private static func newerFirst(_ a: Shot, _ b: Shot) -> Bool {
        let order = a.id.compare(b.id, options: .numeric)
        return order == .orderedSame ? a.display.path > b.display.path : order == .orderedDescending
    }

    // MARK: The active folder

    /// Any thread. Runs `body` with the active folder (created if needed) while renames are held back.
    func withActiveFolder<T>(_ body: (URL) -> T) -> T {
        folderLock.lock()
        defer { folderLock.unlock() }
        let now = today()
        let (name, newDay): (String, Bool) = stateLock.withLock {
            // Only the automatic date folder follows the calendar. A chosen folder stays.
            guard active == activeDay, activeDay != now else { return (active, false) }
            active = now
            activeDay = now
            activeSince = Date()
            return (now, true)
        }
        if newDay {
            saveActive()
            DispatchQueue.main.async { self.publishFolders() }
        }
        let dir = url(of: name)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            reloadSoon()
        }
        return body(dir)
    }

    private func reloadSoon() { DispatchQueue.main.async { self.reload() } }

    func setActive(_ name: String) {
        guard let wanted = try? Self.checked(name) else { return }
        let known = folders.first { $0.name == wanted } ?? folders.first { Self.same($0.name, wanted) }
        makeActive(known?.name ?? wanted)
    }

    private func makeActive(_ name: String) {
        let now = today()
        stateLock.withLock {
            if active != name { activeSince = Date() }
            active = name
            activeDay = now
        }
        saveActive()
        publishFolders()
    }

    private func saveActive() {
        let (name, day) = stateLock.withLock { (active, activeDay) }
        defaults.set(name, forKey: "activeFolder")
        defaults.set(day, forKey: "activeFolderDay")
    }

    private func publishFolders() {
        let (name, since) = stateLock.withLock { (active, activeSince) }
        var list = diskFolders
        if !list.contains(where: { $0.name == name }) { list.append(PhotoFolder(name: name, count: 0, created: since)) }
        list.sort {
            $0.created == $1.created ? $0.name.compare($1.name, options: .numeric) == .orderedAscending : $0.created > $1.created
        }
        if folders != list { folders = list }
        if activeFolder != name { activeFolder = name }
    }

    // MARK: Making and renaming folders

    /// Makes a folder and makes it active. Returns the name used. Throws a PhotoStoreError with a Danish message.
    @discardableResult func createFolder(_ name: String) throws -> String {
        let name = try Self.checked(name)
        let dir = url(of: name)
        if Self.same(name, stateLock.withLock { active }) || Self.fileID(dir) != nil { throw Self.taken(name) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        } catch {
            if (error as? CocoaError)?.code == .fileWriteFileExists { throw Self.taken(name) }
            throw PhotoStoreError(text: "Mappen kunne ikke oprettes.")
        }
        changes += 1
        diskFolders.append(PhotoFolder(name: name, count: 0, created: Date()))
        shotsByFolder[name] = []
        makeActive(name)
        return name
    }

    @discardableResult func renameFolder(_ old: String, to new: String) throws -> String {
        let old = Self.normal(old), new = try Self.checked(new)
        if old == new { return old }

        // Waits for pictures that are being saved right now.
        folderLock.lock()
        defer { folderLock.unlock() }
        let current = stateLock.withLock { active }
        let source = url(of: old), target = url(of: new)
        let sourceID = Self.fileID(source), targetID = Self.fileID(target)
        guard sourceID != nil || old == current else { throw PhotoStoreError(text: "Mappen findes ikke længere.") }
        if let targetID, targetID != sourceID { throw Self.taken(new) }
        if old != current, Self.same(new, current) { throw Self.taken(new) }

        if sourceID != nil {
            if targetID != nil {
                // Same folder, only the letter case differs.
                guard rename(source.path, target.path) == 0 else { throw PhotoStoreError(text: "Mappen kunne ikke omdøbes.") }
            } else {
                do { try FileManager.default.moveItem(at: source, to: target) } catch {
                    if (error as? CocoaError)?.code == .fileWriteFileExists { throw Self.taken(new) }
                    throw PhotoStoreError(text: "Mappen kunne ikke omdøbes.")
                }
            }
            stateLock.withLock { renames.append((old, new)) }
        }

        changes += 1
        func moved(_ file: URL) -> URL {
            let dir = Self.isLook(file) ? target.appendingPathComponent(Self.lookFolder, isDirectory: true) : target
            return dir.appendingPathComponent(file.lastPathComponent, isDirectory: false)
        }
        let before = (shotsByFolder[old] ?? []) + (looksByFolder[old] ?? [])
        let places = Dictionary(before.map { ($0.display, Shot(id: $0.id, files: $0.files.map(moved))) },
                                uniquingKeysWith: { a, _ in a })
        allShots = allShots.map { places[$0.display] ?? $0 }
        var byFolder = shotsByFolder
        if let shots = byFolder.removeValue(forKey: old) { byFolder[new] = shots.map { places[$0.display] ?? $0 } }
        let picks = Set(picked.map { places[$0]?.display ?? $0 })
        pickEdits = Dictionary(pickEdits.map { (places[$0.key]?.display ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        diskFolders = diskFolders.map { $0.name == old ? PhotoFolder(name: new, count: $0.count, created: $0.created) : $0 }
        shotsByFolder = byFolder
        if let looks = looksByFolder.removeValue(forKey: old) { looksByFolder[new] = looks.map { places[$0.display] ?? $0 } }
        if picked != picks { picked = picks }
        if old == current { makeActive(new) } else { publishFolders() }
        return new
    }

    /// Trims the name and refuses what can not be a folder name.
    private static func checked(_ raw: String) throws -> String {
        let name = normal(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        if name.isEmpty { throw PhotoStoreError(text: "Skriv et navn til mappen.") }
        if name.hasPrefix(".") { throw PhotoStoreError(text: "Navnet må ikke starte med punktum.") }
        if name.contains("/") || name.contains(":") {
            throw PhotoStoreError(text: "Navnet må ikke indeholde skråstreg eller kolon.")
        }
        if name.count > 100 { throw PhotoStoreError(text: "Navnet er for langt. Brug højst 100 tegn.") }
        return name
    }

    private static func taken(_ name: String) -> PhotoStoreError {
        PhotoStoreError(text: "Der findes allerede en mappe med navnet \"\(name)\".")
    }

    // MARK: Picks and Trash

    /// Any thread but main. Returns when all stars, copies and deletions asked for so far are done.
    func finishWork() {
        tagQueue.sync {}
        trashQueue.sync {}
    }

    func setPicked(_ shots: [Shot], _ on: Bool) {
        guard !shots.isEmpty else { return }
        pickCalls += 1
        let call = pickCalls, since = stateLock.withLock { renames.count }
        var picks = picked
        for shot in shots {
            let key = place(shot.display, since: since)
            if on { picks.insert(key) } else { picks.remove(key) }
            pickEdits[key] = PickEdit(on: on, call: call)
        }
        if picked != picks { picked = picks }
        tagQueue.async {
            for file in shots.flatMap(\.files) {
                autoreleasepool { _ = self.perform(on: file, since: since) { Self.setTag(on, on: $0) } }
            }
            self.updateCopies(of: shots.flatMap(\.files), on, since: since)
            DispatchQueue.main.async {
                for (url, edit) in self.pickEdits where edit.call == call {
                    self.pickEdits[url]?.writtenAtScan = self.scansStarted
                }
            }
        }
    }

    /// Only on `tagQueue`, so copies end in the same state as the tags.
    private func updateCopies(of files: [URL], _ on: Bool, since: Int) {
        var text: String?
        if on {
            let errors = files.compactMap { file in autoreleasepool { self.addCopy(of: file, since: since) } }
            if let error = errors.first {
                text = "Stjernen er sat, men \(Self.count(errors)) kunne ikke kopieres til mappen \"\(Self.starFolder)\". "
                    + Self.reason(error) + " Fjern stjernen, og sæt den igen for at prøve igen."
            }
        } else {
            let failed = removeCopies(of: files, since: since)
            if !failed.isEmpty {
                text = "Stjernen er fjernet, men \(Self.count(failed)) i mappen \"\(Self.starFolder)\" kunne ikke flyttes til Papirkurven."
            }
        }
        if let text { DispatchQueue.main.async { self.problem = text } }
    }

    private static func count(_ files: [Any]) -> String { files.count == 1 ? "1 fil" : "\(files.count) filer" }

    private static func reason(_ error: Error) -> String {
        switch (error as? CocoaError)?.code {
        case .fileWriteOutOfSpace: return "Disken er fuld."
        case .fileWriteNoPermission, .fileWriteVolumeReadOnly: return "Der kan ikke skrives i mappen."
        default: return "Tjek, at der er plads på disken."
        }
    }

    private static func copyPlace(_ original: URL) -> (dir: URL, file: URL, half: URL) {
        // A starred copy with a look goes to the same place as the starred originals.
        let home = isLook(original) ? original.deletingLastPathComponent().deletingLastPathComponent() : original.deletingLastPathComponent()
        let dir = home.appendingPathComponent(starFolder, isDirectory: true)
        let name = original.lastPathComponent
        return (dir, dir.appendingPathComponent(name, isDirectory: false),
                dir.appendingPathComponent(".\(name).a7tether", isDirectory: false))
    }

    private func addCopy(of file: URL, since: Int) -> Error? {
        var problem: Error?
        let ok = perform(on: file, since: since) { original in
            problem = Self.makeCopy(of: original)
            return problem == nil
        }
        // An original that is gone, for example just moved to the Trash, needs no copy.
        return ok || !Self.exists(place(file, since: since)) ? nil : problem
    }

    private static func makeCopy(of original: URL) -> Error? {
        let fm = FileManager.default, (dir, file, half) = copyPlace(original)
        unlink(half.path)
        if exists(file) { return nil }
        do {
            // Fails if the folder itself is gone, so a renamed folder is not made again.
            if !exists(dir) { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
            try fm.copyItem(at: original, to: half)
            chflags(half.path, 0)   // a locked picture gives a locked copy, which can not be renamed
            try fm.moveItem(at: half, to: file)
            return nil
        } catch {
            chflags(half.path, 0)
            unlink(half.path)
            removeIfEmpty(dir)
            return exists(file) ? nil : error
        }
    }

    /// Moves the copies to the Trash. Returns those that could not be moved.
    private func removeCopies(of files: [URL], since: Int) -> [URL] {
        let failed = files.compactMap { file -> URL? in
            autoreleasepool {
                let ok = perform(on: file, since: since) { original in
                    let (_, copy, half) = Self.copyPlace(original)
                    unlink(half.path)
                    // No folder means it was renamed just now, so look again there.
                    if !Self.exists(copy) { return Self.exists(original.deletingLastPathComponent()) }
                    return (try? self.moveToTrash(copy)) != nil
                }
                let copy = Self.copyPlace(place(file, since: since)).file
                return ok || !Self.exists(copy) ? nil : copy
            }
        }
        for (_, some) in Dictionary(grouping: files, by: { $0.deletingLastPathComponent() }) {
            _ = perform(on: some[0], since: since) { original in
                Self.removeIfEmpty(Self.copyPlace(original).dir)
                return Self.exists(original.deletingLastPathComponent())
            }
        }
        return failed
    }

    private static func removeIfEmpty(_ dir: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
              names.allSatisfy({ $0 == ".DS_Store" }) else { return }
        if !names.isEmpty { unlink(dir.appendingPathComponent(".DS_Store").path) }
        rmdir(dir.path)   // refuses if something was put there meanwhile
    }

    private static func exists(_ url: URL) -> Bool { fileID(url) != nil }

    private static func setTag(_ on: Bool, on file: URL) -> Bool {
        let item = NSURL(fileURLWithPath: file.path)   // fresh object, so no cached values
        do {
            let old = try item.resourceValues(forKeys: [.tagNamesKey])[.tagNamesKey] as? [String] ?? []
            if old.contains(pickTag) == on { return true }
            let new = on ? old + [pickTag] : old.filter { $0 != pickTag }
            let others = rawTags(file).filter { $0.split(separator: "\n").first.map(String.init) != pickTag }
            try item.setResourceValue(new as NSArray, forKey: .tagNamesKey)
            // macOS drops the colour of tags Finder does not know, so put the others back as they were.
            if others.contains(where: { $0.contains("\n") }),
               let data = try? PropertyListSerialization.data(fromPropertyList: others + (on ? [pickTag + "\n0"] : []),
                                                              format: .binary, options: 0) {
                _ = data.withUnsafeBytes { setxattr(file.path, tagAttribute, $0.baseAddress, data.count, 0, 0) }
            }
            return true
        } catch { return false }
    }

    private static let tagAttribute = "com.apple.metadata:_kMDItemUserTags"

    /// Tags as stored: "name\ncolour number".
    private static func rawTags(_ file: URL) -> [String] {
        let size = getxattr(file.path, tagAttribute, nil, 0, 0, 0)
        guard size > 0 else { return [] }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(file.path, tagAttribute, $0.baseAddress, size, 0, 0) }
        guard read == size else { return [] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String] ?? []
    }

    /// Moves all files of the shots, and their copies in "Stjernemarkerede", to the Trash (never deletes for good).
    /// Returns the files that could not be moved.
    func trash(_ shots: [Shot], then done: @escaping ([URL]) -> Void) {
        let files = shots.flatMap(\.files), since = stateLock.withLock { renames.count }
        trashQueue.async {
            var gone: [URL] = [], failed: [URL] = []
            for file in files {
                autoreleasepool {
                    let ok = self.perform(on: file, since: since) {
                        (try? self.moveToTrash($0)) != nil
                    }
                    if ok { gone.append(file) } else { failed.append(file) }
                }
            }
            DispatchQueue.main.async { self.forget(Set(gone.map { self.place($0, since: since) })) }
            // After star work that is already waiting, so no copy turns up later. A picture that stayed keeps its copy.
            let lost = files.filter { !Self.exists(self.place($0, since: since)) }
            self.tagQueue.async {
                let copies = self.removeCopies(of: lost, since: since)
                DispatchQueue.main.async {
                    if !failed.isEmpty { self.reload() }
                    done(failed.map { self.place($0, since: since) } + copies)
                }
            }
        }
    }

    private func forget(_ gone: Set<URL>) {
        guard !gone.isEmpty else { return }
        changes += 1
        var picks = picked
        func left(_ shot: Shot) -> Shot? {
            let files = shot.files.filter { !gone.contains($0) }
            if files.count == shot.files.count { return shot }
            let wasPicked = picks.remove(shot.display) != nil
            guard !files.isEmpty else { return nil }
            let rest = Shot(id: shot.id, files: files)
            if wasPicked { picks.insert(rest.display) }
            return rest
        }
        let byFolder = shotsByFolder.mapValues { $0.compactMap(left) }
        let looks = looksByFolder.mapValues { $0.compactMap(left) }.filter { !$0.value.isEmpty }
        // Same filter without touching the picks again.
        allShots = allShots.compactMap { shot in
            let files = shot.files.filter { !gone.contains($0) }
            return files.isEmpty ? nil : files.count == shot.files.count ? shot : Shot(id: shot.id, files: files)
        }
        diskFolders = diskFolders.map { PhotoFolder(name: $0.name, count: byFolder[$0.name]?.count ?? $0.count, created: $0.created) }
        shotsByFolder = byFolder
        looksByFolder = looks
        if picked != picks { picked = picks }
        publishFolders()
    }

    // MARK: Paths

    /// One spelling of every name, since "å" can be stored in two ways and URLs compare byte by byte.
    private static func normal(_ name: String) -> String { name.precomposedStringWithCanonicalMapping }
    private static func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }
    private func url(of folder: String) -> URL { root.appendingPathComponent(Self.normal(folder), isDirectory: true) }

    private static func fileID(_ url: URL) -> [UInt64]? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? [UInt64(bitPattern: Int64(info.st_dev)), info.st_ino] : nil
    }

    /// Where a file is now, if its folder was renamed after rename number `since`.
    private func place(_ file: URL, since: Int) -> URL {
        func plain(_ url: URL) -> String { url.path.hasPrefix("/private/") ? String(url.path.dropFirst(8)) : url.path }
        let look = Self.isLook(file)
        let dir = look ? file.deletingLastPathComponent().deletingLastPathComponent() : file.deletingLastPathComponent()
        guard plain(dir.deletingLastPathComponent()) == plain(root) else { return file }
        var folder = Self.normal(dir.lastPathComponent)
        for step in stateLock.withLock({ renames[since...] }) where step.from == folder { folder = step.to }
        let home = look ? url(of: folder).appendingPathComponent(Self.lookFolder, isDirectory: true) : url(of: folder)
        return home.appendingPathComponent(Self.normal(file.lastPathComponent), isDirectory: false)
    }

    /// Background only. Runs `work` on the file, again if its folder was renamed in the meantime.
    private func perform(on file: URL, since: Int, _ work: (URL) -> Bool) -> Bool {
        while true {
            let steps = stateLock.withLock { renames.count }
            if work(place(file, since: since)) { return true }
            folderLock.withLock {}   // let a rename that is under way finish
            if stateLock.withLock({ renames.count }) == steps { return false }
        }
    }
}

struct PhotoStoreError: LocalizedError { let text: String; var errorDescription: String? { text } }
