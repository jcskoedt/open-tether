// The app used to be called A7 Tether (bundle id local.a7tether). This keeps an existing user's
// choices and folders: the old choices are copied once, and the old folders stay in use when they are there and
// the new ones are not. Nothing is ever moved, renamed or deleted, and the old choices are only read.
import Foundation

let appName = "Open Tether"
let oldAppName = "A7 Tether"
let oldPrefsDomain = "local.a7tether"
/// Set in the new domain once the old choices have been copied, so it happens only once.
let prefsCopiedKey = "copiedFromA7Tether"

/// base/Open Tether, unless only base/A7 Tether exists: then that one, so an existing user's folder stays in use.
/// Creates nothing.
func appFolder(in base: URL, new: String = appName, old: String = oldAppName) -> URL {
    let fm = FileManager.default
    let newDir = base.appendingPathComponent(new, isDirectory: true)
    let oldDir = base.appendingPathComponent(old, isDirectory: true)
    var isDir: ObjCBool = false
    if !fm.fileExists(atPath: newDir.path), fm.fileExists(atPath: oldDir.path, isDirectory: &isDir), isDir.boolValue {
        return oldDir
    }
    return newDir
}

/// Copies every choice from the old app's domain into `d`, the first time only. True if it copied this time.
@discardableResult
func copyOldPrefs(from domain: String = oldPrefsDomain, into d: UserDefaults) -> Bool {
    guard !d.bool(forKey: prefsCopiedKey) else { return false }
    for (key, value) in UserDefaults.standard.persistentDomain(forName: domain) ?? [:] { d.set(value, forKey: key) }
    d.set(true, forKey: prefsCopiedKey)
    return true
}

/// Part of A7TETHER_SELFTEST=nocamera. Only temporary folders and test domains, never ~/Pictures or the real choices.
enum RenameSelfTest {
    static func run(_ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("opentether-rename-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let newDir = base.appendingPathComponent(appName, isDirectory: true)
        let oldDir = base.appendingPathComponent(oldAppName, isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)

        check(appFolder(in: base).path == newDir.path, "rename: new user gets the Open Tether folder")
        check(!fm.fileExists(atPath: newDir.path), "rename: choosing the folder creates nothing")
        let picture = oldDir.appendingPathComponent("2026-11-28/A7_20261128-101500.jpg")
        try? fm.createDirectory(at: picture.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: picture.path, contents: Data([1, 2, 3]))
        check(appFolder(in: base).path == oldDir.path, "rename: an existing A7 Tether folder stays in use")
        check(fm.fileExists(atPath: picture.path) && !fm.fileExists(atPath: newDir.path),
              "rename: the old folder and its pictures stay where they are")
        try? fm.createDirectory(at: newDir, withIntermediateDirectories: true)
        check(appFolder(in: base).path == newDir.path && fm.fileExists(atPath: picture.path),
              "rename: with both folders the new one is used and the old one is left alone")
        let other = base.appendingPathComponent("fil", isDirectory: true)
        try? fm.createDirectory(at: other, withIntermediateDirectories: true)
        fm.createFile(atPath: other.appendingPathComponent(oldAppName).path, contents: Data())
        check(appFolder(in: other).path == other.appendingPathComponent(appName).path,
              "rename: a file called A7 Tether is not taken for the folder")

        // Fixed names, emptied before and after, so test runs do not pile up files in ~/Library/Preferences.
        let oldName = "io.github.jcskoedt.opentether.selftest-old", newName = "io.github.jcskoedt.opentether.selftest-new"
        let noneName = "io.github.jcskoedt.opentether.selftest-none"
        guard let oldD = UserDefaults(suiteName: oldName), let newD = UserDefaults(suiteName: newName) else {
            check(false, "rename: test domains"); return
        }
        for name in [oldName, newName, noneName] { oldD.removePersistentDomain(forName: name) }
        defer { oldD.removePersistentDomain(forName: oldName); newD.removePersistentDomain(forName: newName) }
        let before: [String: Any] = ["grid": true, "crop": "4:5", "rotation": 90, "lutStrength": ["Varm/a.cube": 0.4],
                                     "lookFavorites": ["Varm/a.cube"], "lensNarrow": ["FE 28-70mm": 22.0]]
        oldD.setPersistentDomain(before, forName: oldName)
        check(copyOldPrefs(from: oldName, into: newD), "rename: first launch copies the old choices")
        check(newD.bool(forKey: "grid") && newD.string(forKey: "crop") == "4:5" && newD.integer(forKey: "rotation") == 90
              && (newD.dictionary(forKey: "lutStrength")?["Varm/a.cube"] as? Double) == 0.4
              && newD.stringArray(forKey: "lookFavorites") == ["Varm/a.cube"]
              && (newD.dictionary(forKey: "lensNarrow")?["FE 28-70mm"] as? Double) == 22,
              "rename: every old choice is in the new place")
        check(newD.bool(forKey: prefsCopiedKey), "rename: the copy is marked as done")
        newD.set("1:1", forKey: "crop")
        check(!copyOldPrefs(from: oldName, into: newD) && newD.string(forKey: "crop") == "1:1",
              "rename: next launch copies nothing and keeps the new choice")
        let after = UserDefaults.standard.persistentDomain(forName: oldName) ?? [:]
        check(after.count == before.count && after["crop"] as? String == "4:5" && after[prefsCopiedKey] == nil,
              "rename: the old choices are left as they were")
        check(copyOldPrefs(from: noneName, into: oldD) && oldD.bool(forKey: prefsCopiedKey),
              "rename: no old choices is fine and is marked as done too")
        oldD.removeObject(forKey: prefsCopiedKey)
        oldD.removePersistentDomain(forName: noneName)
    }
}
