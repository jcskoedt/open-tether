// The user's own LUTs: every .cube file in a chosen folder and its subfolders.
// Read off the main thread. The tables go to a temporary file that is mapped into memory,
// so a folder with hundreds of large LUTs does not fill the memory.
import Foundation

/// Where the 16-bit tables of the looks from one reading of the folder lie.
final class LutStore {
    let data: Data
    let base: Int
    init(data: Data, base: Int) { self.data = data; self.base = base }
}

/// One .cube file read into a table that Core Image can use: input 0...1, values 0...65535, red fastest.
struct CubeFile {
    var title: String?
    var size: Int
    var values: [UInt16]

    /// The largest table Core Image is given. Larger ones are resampled.
    static let maxSize = 65

    /// nil when the file is broken or is a 1D LUT.
    static func parse(_ data: Data) -> CubeFile? {
        var title: String?
        var size = 0
        var lo: [Float] = [0, 0, 0], hi: [Float] = [1, 1, 1]
        var v: [Float] = []
        let ok: Bool = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            let end = raw.count
            var i = 0
            func blank(_ c: UInt8) -> Bool { c == 32 || c == 9 }
            func lineEnd(_ c: UInt8) -> Bool { c == 10 || c == 13 }
            func skipLine() { while i < end, !lineEnd(p[i]) { i += 1 } }
            func number() -> Float? {
                while i < end, blank(p[i]) { i += 1 }
                var neg = false
                if i < end, p[i] == 45 || p[i] == 43 { neg = p[i] == 45; i += 1 }
                var m = 0.0, digits = 0
                while i < end, p[i] >= 48, p[i] <= 57 { m = m * 10 + Double(p[i] - 48); i += 1; digits += 1 }
                if i < end, p[i] == 46 {
                    i += 1
                    var f = 0.1
                    while i < end, p[i] >= 48, p[i] <= 57 { m += Double(p[i] - 48) * f; f *= 0.1; i += 1; digits += 1 }
                }
                guard digits > 0 else { return nil }
                if i < end, p[i] == 101 || p[i] == 69 {
                    i += 1
                    var eneg = false
                    if i < end, p[i] == 45 || p[i] == 43 { eneg = p[i] == 45; i += 1 }
                    var e = 0
                    while i < end, p[i] >= 48, p[i] <= 57 { e = e * 10 + Int(p[i] - 48); i += 1 }
                    m *= pow(10, Double(eneg ? -e : e))
                }
                if i < end, !blank(p[i]), !lineEnd(p[i]) { return nil }
                return Float(neg ? -m : m)
            }
            func word() -> String {
                let s = i
                while i < end, !blank(p[i]), !lineEnd(p[i]) { i += 1 }
                return String(decoding: UnsafeBufferPointer(start: p + s, count: i - s), as: UTF8.self)
            }
            while i < end {
                while i < end, blank(p[i]) || lineEnd(p[i]) { i += 1 }
                guard i < end else { break }
                let c = p[i]
                if c == 35 { skipLine(); continue }  // # comment
                if (c >= 48 && c <= 57) || c == 45 || c == 43 || c == 46 {
                    guard let r = number(), let g = number(), let b = number() else { return false }
                    v.append(r); v.append(g); v.append(b)
                    skipLine()
                    continue
                }
                let w = word()
                switch w {
                case "TITLE":
                    let s = i
                    skipLine()
                    let t = String(decoding: UnsafeBufferPointer(start: p + s, count: i - s), as: UTF8.self)
                        .trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    if !t.isEmpty { title = t }
                case "LUT_3D_SIZE":
                    guard let n = number(), n >= 2, n <= 256, n == n.rounded() else { return false }
                    size = Int(n)
                case "DOMAIN_MIN", "DOMAIN_MAX":
                    guard let r = number(), let g = number(), let b = number() else { return false }
                    if w == "DOMAIN_MIN" { lo = [r, g, b] } else { hi = [r, g, b] }
                case "LUT_3D_INPUT_RANGE":
                    guard let a = number(), let b = number() else { return false }
                    lo = [a, a, a]; hi = [b, b, b]
                case "LUT_1D_SIZE", "LUT_1D_INPUT_RANGE":
                    return false  // 1D LUTs and shaper LUTs are not supported
                default:
                    break  // other keywords are ignored
                }
                skipLine()
            }
            return true
        }
        guard ok, size >= 2, v.count == size * size * size * 3, (0..<3).allSatisfy({ hi[$0] > lo[$0] }) else { return nil }
        let plain = lo == [0, 0, 0] && hi == [1, 1, 1] && size <= maxSize
        let n = plain ? size : min(size, maxSize)
        var out = [UInt16](repeating: 0, count: n * n * n * 3)
        func q(_ x: Float) -> UInt16 { UInt16((min(max(x, 0), 1) * 65535).rounded()) }
        if plain {
            for k in 0..<v.count { out[k] = q(v[k]) }
        } else {
            // Resample so the table covers input 0...1, which is what Core Image expects.
            let last = Float(size - 1)
            func at(_ r: Int, _ g: Int, _ b: Int, _ ch: Int) -> Float { v[((b * size + g) * size + r) * 3 + ch] }
            func pos(_ x: Float, _ ch: Int) -> (Int, Float) {
                let t = min(max((x - lo[ch]) / (hi[ch] - lo[ch]), 0), 1) * last
                let i0 = min(Int(t), size - 2)
                return (i0, t - Float(i0))
            }
            var k = 0
            for b in 0..<n { for g in 0..<n { for r in 0..<n {
                let x = (Float(r), Float(g), Float(b)), step = 1 / Float(n - 1)
                let (r0, fr) = pos(x.0 * step, 0), (g0, fg) = pos(x.1 * step, 1), (b0, fb) = pos(x.2 * step, 2)
                for ch in 0..<3 {
                    func lerp(_ a: Float, _ b: Float, _ f: Float) -> Float { a + (b - a) * f }
                    let c00 = lerp(at(r0, g0, b0, ch), at(r0 + 1, g0, b0, ch), fr)
                    let c10 = lerp(at(r0, g0 + 1, b0, ch), at(r0 + 1, g0 + 1, b0, ch), fr)
                    let c01 = lerp(at(r0, g0, b0 + 1, ch), at(r0 + 1, g0, b0 + 1, ch), fr)
                    let c11 = lerp(at(r0, g0 + 1, b0 + 1, ch), at(r0 + 1, g0 + 1, b0 + 1, ch), fr)
                    out[k] = q(lerp(lerp(c00, c10, fg), lerp(c01, c11, fg), fb))
                    k += 1
                }
            } } }
        }
        return CubeFile(title: title, size: n, values: out)
    }
}

enum LutFolder {
    /// One .cube file as found on disk. A list of these tells cheaply whether the folder has changed.
    struct Stamp: Equatable {
        let rel: String
        let date: Date?
        let size: Int
    }

    struct Result {
        var looks: [Look] = []
        /// Files that could not be used, relative to the folder.
        var skipped: [String] = []
        var missing = false
        /// LUTs for log video (S-Log, LogC ...) that were left out.
        var hiddenLog = 0
        var stamps: [Stamp] = []
    }

    /// Names that tell the LUT expects log video from the camera, not a normal picture.
    private static let logPattern = try! NSRegularExpression(pattern: "(^|[^a-z])([svfcnd]-?log|logc|log-log)", options: [])
    static func isLog(_ rel: String) -> Bool {
        let s = rel.lowercased()
        return logPattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Every .cube file in the folder and its subfolders, sorted. nil when the folder is not there.
    static func list(_ root: URL) -> [Stamp]? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        let real = root.resolvingSymlinksInPath()
        let rootPath = real.standardizedFileURL.path
        var out: [Stamp] = []
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        if let e = fm.enumerator(at: real, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            for case let url as URL in e where url.pathExtension.lowercased() == "cube" {
                let path = url.standardizedFileURL.path
                let rel = path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : url.lastPathComponent
                let v = try? url.resolvingSymlinksInPath().resourceValues(forKeys: Set(keys))
                out.append(Stamp(rel: rel, date: v?.contentModificationDate, size: v?.fileSize ?? 0))
            }
        }
        return out.sorted { $0.rel.localizedStandardCompare($1.rel) == .orderedAscending }
    }

    /// Reads the .cube files. Log LUTs only when asked. Slow: never call it on the main thread.
    static func read(_ root: URL, stamps: [Stamp]? = nil, includeLog: Bool = false) -> Result {
        let fm = FileManager.default
        guard let all = stamps ?? list(root) else { return Result(missing: true) }
        let files = includeLog ? all : all.filter { !isLog($0.rel) }
        var result = Result(hiddenLog: all.count - files.count, stamps: all)
        guard !files.isEmpty else { return result }
        let real = root.resolvingSymlinksInPath()

        let tmp = fm.temporaryDirectory.appendingPathComponent("a7tether-luts-\(UUID().uuidString).bin")
        guard fm.createFile(atPath: tmp.path, contents: nil), let out = try? FileHandle(forWritingTo: tmp) else {
            result.skipped = files.map(\.rel)
            return result
        }
        defer { try? fm.removeItem(at: tmp) }  // the mapping below keeps the data
        struct Entry { let cube: CubeFile; let offset: Int }
        var entries = [Entry?](repeating: nil, count: files.count)
        var offset = 0
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: files.count) { k in
            let url = real.appendingPathComponent(files[k].rel)
            guard let d = try? Data(contentsOf: url, options: .mappedIfSafe), var cube = CubeFile.parse(d) else { return }
            let bytes = cube.values.withUnsafeBufferPointer { Data(buffer: $0) }
            cube.values = []
            lock.lock()
            defer { lock.unlock() }
            guard (try? out.write(contentsOf: bytes)) != nil else { return }
            entries[k] = Entry(cube: cube, offset: offset)
            offset += bytes.count
        }
        try? out.close()
        guard offset > 0, let mapped = try? Data(contentsOf: tmp, options: .alwaysMapped) else {
            result.skipped = files.map(\.rel)
            return result
        }
        let store = LutStore(data: mapped, base: 0)
        let groups = groupNames(files.map(\.rel), root: root.lastPathComponent)
        for (k, f) in files.enumerated() {
            guard let e = entries[k] else { result.skipped.append(f.rel); continue }
            let key = ((f.rel as NSString).lastPathComponent as NSString).deletingPathExtension
            result.looks.append(Look(key: key, group: groups[k], size: e.cube.size, offset: e.offset, store: store,
                                     file: f.rel, title: e.cube.title))
        }
        return result
    }

    /// "SONY_A7II_CUSTOM / 1_NORMAL_OPTAGELSE". When every file lies in a folder with the same last name, that level
    /// says nothing and is left out. Files right in the chosen folder get its name.
    static func groupNames(_ rels: [String], root: String) -> [String] {
        let dirs = rels.map { $0.split(separator: "/").dropLast().map(String.init) }
        let lasts = Set(dirs.map { $0.last ?? "" })
        let drop = dirs.allSatisfy { $0.count >= 2 } && lasts.count == 1
        return dirs.map { d in
            let parts = drop ? Array(d.dropLast()) : d
            return parts.isEmpty ? root : parts.joined(separator: " / ")
        }
    }
}
