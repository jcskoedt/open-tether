// Part of A7TETHER_SELFTEST=looks: reading .cube files and the LUT folder. Every LUT used here is written by the test.
// A7TETHER_LUTDIR=<folder> is the folder for the rest of the looks test; A7TETHER_EXPECT_LOOKS=<n> how many it must show.
// Without A7TETHER_LUTDIR the test checks the state with no folder chosen.
import SwiftUI
import AppKit

enum LooksSelfTest {
    /// Runs on the self-test's own thread. Returns false when there are no looks, so the rest of the test is skipped.
    static func run(check: (Bool, String) -> Void) -> Bool {
        func log(_ s: String) { print("SELFTEST " + s); fflush(stdout) }
        func onMain<T>(_ f: () -> T) -> T { DispatchQueue.main.sync(execute: f) }
        func wait(_ seconds: Double, _ cond: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if onMain(cond) { return true }
                usleep(100_000)
            }
            return false
        }
        let looks = onMain { Looks.shared }, cam = onMain { Camera.shared }
        check(wait(60) { !looks.loading }, "LUT folder read (\(onMain { looks.folderText }))")

        // A small picture with many colours, and how far two pictures are apart (largest difference, 0-255).
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func bytes(_ img: CGImage) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: img.width * img.height * 4)
            px.withUnsafeMutableBytes { buf in
                let ctx = CGContext(data: buf.baseAddress, width: img.width, height: img.height, bitsPerComponent: 8,
                                    bytesPerRow: img.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                ctx?.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            }
            return px
        }
        let n = 24
        var src = [UInt8](repeating: 255, count: n * n * 4)
        for y in 0..<n { for x in 0..<n {
            let i = (y * n + x) * 4
            src[i] = UInt8(x * 255 / (n - 1)); src[i + 1] = UInt8(y * 255 / (n - 1)); src[i + 2] = UInt8((x * 7 + y * 13) % 256)
        } }
        let picture = src.withUnsafeMutableBytes { buf in
            CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: space,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        }!
        let input = bytes(picture)
        func render(_ look: Look, _ s: Double) -> [UInt8] { bytes(onMain { looks.render(picture, look: look, strength: s) }) }
        func diff(_ a: [UInt8], _ b: [UInt8]) -> Int {
            var d = 0
            for i in 0..<a.count where i % 4 != 3 { d = max(d, abs(Int(a[i]) - Int(b[i]))) }
            return d
        }
        /// What a LUT that does `f` should give, worked out pixel by pixel.
        func expected(_ f: (Int, Int, Int) -> (Int, Int, Int)) -> [UInt8] {
            var out = input
            for i in stride(from: 0, to: out.count, by: 4) {
                let v = f(Int(input[i]), Int(input[i + 1]), Int(input[i + 2]))
                out[i] = UInt8(v.0); out[i + 1] = UInt8(v.1); out[i + 2] = UInt8(v.2)
            }
            return out
        }

        // Reading .cube files, with files made here.
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("a7tether-cubetest-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        func write(_ rel: String, _ text: String) {
            let url = tmp.appendingPathComponent(rel)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        func cube(_ size: Int, _ head: String, _ f: (Double, Double, Double) -> (Double, Double, Double)) -> String {
            var t = head + "LUT_3D_SIZE \(size)\n"
            let s = Double(size - 1)
            for b in 0..<size { for g in 0..<size { for r in 0..<size {
                let v = f(Double(r) / s, Double(g) / s, Double(b) / s)
                t += String(format: "%.6f %.6f %.6f\n", v.0, v.1, v.2)
            } } }
            return t
        }
        try? fm.createDirectory(at: tmp.appendingPathComponent("tom"), withIntermediateDirectories: true)
        let none = LutFolder.read(tmp.appendingPathComponent("tom"))
        check(none.looks.isEmpty && none.skipped.isEmpty && !none.missing, "empty LUT folder: no looks, nothing skipped")
        check(LutFolder.read(tmp.appendingPathComponent("findes-ikke")).missing, "missing LUT folder is noticed")
        write("test/Varm/varm.cube", cube(5, "# made by the self-test\r\nTITLE \"Varm test\"\r\nDOMAIN_MIN 0 0 0\r\nDOMAIN_MAX 1 1 1\r\n") {
            (min($0 + 0.1, 1), $1, $2 * 0.9) }.replacingOccurrences(of: "\n", with: "\r\n"))
        write("test/Bred/bred.cube", cube(2, "DOMAIN_MIN 0 0 0\nDOMAIN_MAX 2 2 2\n") { ($0 * 2, $1 * 2, $2 * 2) })
        write("test/range.cube", cube(3, "LUT_3D_INPUT_RANGE 0.0 1.0\n") { ($0, $1, $2) })
        write("test/Stor/stor.cube", cube(70, "") { ($0, $1, $2) })
        write("test/Kendte/negativ.cube", cube(2, "") { (1 - $0, 1 - $1, 1 - $2) })
        write("test/Kendte/bytte.cube", cube(2, "") { ($1, $2, $0) })
        write("test/S-Log3/slog.cube", cube(2, "") { ($0, $1, $2) })
        write("test/Video_FLOG_test.cube", cube(2, "") { ($0, $1, $2) })
        write("test/kort.cube", "LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n")
        write("test/en-d.cube", "LUT_1D_SIZE 3\n0 0 0\n0.5 0.5 0.5\n1 1 1\n")
        write("test/tekst.cube", "Hej med dig\nLUT_3D_SIZE to\n")
        write("test/tom.cube", "")
        write("test/Varm/._skjult.cube", "x")
        write("test/noter.txt", "ikke en LUT")
        let t0 = Date()
        let r = LutFolder.read(tmp.appendingPathComponent("test"))
        let got = Dictionary(r.looks.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        check(r.looks.count == 6 && r.skipped.sorted() == ["en-d.cube", "kort.cube", "tekst.cube", "tom.cube"],
              "broken .cube files are skipped: \(r.looks.count) read, \(r.skipped.count) skipped (\(r.skipped.joined(separator: ", "))) in \(String(format: "%.2f", Date().timeIntervalSince(t0))) s")
        check(r.hiddenLog == 2 && LutFolder.read(tmp.appendingPathComponent("test"), includeLog: true).looks.count == 8,
              "log LUTs left out unless asked for (\(r.hiddenLog) hidden)")
        let logNames = ["SONY/2_SLOG2_PP7/a.cube": true, "ARRI/x_ARRI_LogC4_LUTs/a.cube": true, "V-Log/a.cube": true, "a_log-log.cube": true,
                        "1_NORMAL_OPTAGELSE/a.cube": false, "Catalog/a.cube": false, "Dialog_blog.cube": false]
        check(logNames.allSatisfy { LutFolder.isLog($0.key) == $0.value }, "log LUTs known by name (S-Log, LogC, V-Log, not Catalog)")
        check(LutFolder.groupNames(["A/Normal/x.cube", "B/Normal/y.cube"], root: "R") == ["A", "B"]
              && LutFolder.groupNames(["A/x.cube", "B/C/y.cube", "z.cube"], root: "R") == ["A", "B / C", "R"],
              "group names: subfolder path, a level all files share is left out")
        check(got["varm"]?.group == "Varm" && got["range"]?.group == "test" && got["varm"]?.name == "Varm test",
              "subfolder becomes the group, TITLE the name (\(r.looks.map { "\($0.group)/\($0.name)" }.joined(separator: ", ")))")
        check(got["stor"]?.size == CubeFile.maxSize && got["bred"]?.size == 2, "LUT_3D_SIZE 70 and 2 can be used")
        for k in ["bred", "range", "stor"] {
            if let l = got[k] { check(diff(render(l, 1), input) <= 2, "\(k).cube (no change, \(k == "bred" ? "DOMAIN_MAX 2" : "size \(l.size)")) leaves the picture as it is (\(diff(render(l, 1), input)))") }
            else { check(false, "\(k).cube read") }
        }
        if let l = got["negativ"], let b = got["bytte"] {
            let d1 = diff(render(l, 1), expected { (255 - $0, 255 - $1, 255 - $2) })
            let d2 = diff(render(b, 1), expected { ($1, $2, $0) })
            let d3 = diff(render(l, 0.5), expected { _, _, _ in (128, 128, 128) })
            check(d1 <= 2 && d2 <= 2 && d3 <= 2, "known LUTs give the expected pixels: negative \(d1), channel swap \(d2), negative at 50 % \(d3) (0-255)")
        } else { check(false, "negativ.cube and bytte.cube read") }
        if let v = got["varm"] {
            let out = render(v, 1)
            var red = 0, blue = 0, count = 0
            for i in stride(from: 0, to: out.count, by: 4) where input[i] < 200 && input[i + 2] > 60 {
                red += Int(out[i]) - Int(input[i]); blue += Int(out[i + 2]) - Int(input[i + 2]); count += 1
            }
            check(red > 10 * count && blue < 0, "warm test LUT: redder and less blue")
        }

        guard let dir = env["A7TETHER_LUTDIR"], !dir.isEmpty else {
            check(wait(20) { cam.shots.count >= 1 }, "a picture to look at")
            onMain { looks.open = true; cam.show(cam.shots[0]) }
            check(onMain { looks.all.isEmpty && looks.folder == nil && !looks.loading }, "no LUT folder: the strip asks for one")
            usleep(1_000_000)
            return false
        }

        // The app with a folder the test can change.
        let mine = tmp.appendingPathComponent("mine", isDirectory: true)
        func add(_ rel: String, _ f: @escaping (Double, Double, Double) -> (Double, Double, Double)) {
            let url = mine.appendingPathComponent(rel)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? cube(9, "", f).write(to: url, atomically: true, encoding: .utf8)
        }
        add("Varm/a.cube") { (min($0 + 0.1, 1), $1, $2) }
        add("Varm/b.cube") { (min($0 + 0.2, 1), $1, $2) }
        add("Kold/c.cube") { ($0, $1, min($2 + 0.1, 1)) }
        add("SLOG2/d.cube") { ($0, $1, $2) }
        onMain { looks.use(mine) }
        check(wait(30) { !looks.loading && looks.all.count == 3 && looks.hiddenLog == 1 },
              "own folder: \(onMain { looks.all.count }) looks, \(onMain { looks.hiddenLogText })")
        check(onMain { looks.groups } == ["Kold", "Varm"] && onMain { looks.all.allSatisfy { looks.strength(of: $0) == 1 } },
              "groups from subfolders (\(onMain { looks.groups.joined(separator: ", ") })), every LUT starts at 100 %")
        if let a = onMain({ looks.all.first { $0.key == "a" } }), let b = onMain({ looks.all.first { $0.key == "b" } }) {
            onMain { looks.current = a; looks.strengths[a.strengthKey] = 0.4; looks.favorites.insert(a.favoriteKey) }
            check(onMain { looks.strength(of: b) == 1 && (prefs.dictionary(forKey: "lutStrength")?["Varm/a.cube"] as? Double) == 0.4 },
                  "strength remembered per LUT (Varm/a.cube 40 %, Varm/b.cube still 100 %)")
            let reads = onMain { looks.reads }
            onMain { looks.open = false; looks.open = true }
            usleep(1_000_000)
            check(onMain { looks.reads == reads && !looks.loading }, "opening the strip with no changes does not read the files again")
            add("Kold/ny.cube") { ($0 * 0.9, $1, $2) }
            onMain { looks.open = false; looks.open = true }
            check(wait(10) { looks.all.count == 4 }, "a new .cube file shows up when the strip opens")
            try? fm.removeItem(at: mine.appendingPathComponent("Kold/c.cube"))
            onMain { NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp) }
            check(wait(10) { looks.all.count == 3 }, "a deleted .cube file goes when the app becomes active")
            check(onMain { looks.current?.id == "Varm/a.cube" && looks.strength(of: looks.current!) == 0.4 && looks.favorites.contains("a.cube") },
                  "the look that is on, its strength and favourite stay after the folder is read again")
            onMain { looks.showLog = true }
            check(wait(10) { !looks.loading && looks.all.count == 4 && looks.all.contains { $0.key == "d" } }, "\"Vis log-LUTs\" shows them")
            onMain { looks.showLog = false; looks.current = nil; looks.favorites.remove(a.favoriteKey) }
            check(wait(10) { !looks.loading && looks.all.count == 3 }, "and hides them again")
        } else { check(false, "a.cube and b.cube read") }

        // Hundreds of LUTs must not stop the app while they are read.
        let many = tmp.appendingPathComponent("mange", isDirectory: true), one = tmp.appendingPathComponent("en.cube")
        try? cube(33, "", { ($0 * 0.95, $1, $2) }).write(to: one, atomically: true, encoding: .utf8)
        for c in 1...8 {
            let sub = many.appendingPathComponent("Kopi \(c)", isDirectory: true)
            try? fm.createDirectory(at: sub, withIntermediateDirectories: true)
            for k in 1...30 { try? fm.createSymbolicLink(at: sub.appendingPathComponent("lut \(k).cube"), withDestinationURL: one) }
        }
        let start = Date()
        onMain { looks.use(many) }
        let call = Date().timeIntervalSince(start)
        var slowest = 0.0
        while onMain({ looks.loading }) && Date().timeIntervalSince(start) < 120 {
            let p = Date()
            onMain {}
            slowest = max(slowest, Date().timeIntervalSince(p))
            usleep(50_000)
        }
        let loaded = onMain { looks.all.count }
        check(loaded == 240 && call < 0.2 && slowest < 0.3,
              "\(loaded) LUTs read in \(String(format: "%.1f", Date().timeIntervalSince(start))) s off the main thread (main thread answered within \(String(format: "%.2f", slowest)) s)")

        // The folder for the rest of the test.
        onMain { looks.use(URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)) }
        check(wait(120) { !looks.loading && !looks.all.isEmpty }, "LUT folder for the test: \(onMain { looks.folderText }) \(onMain { looks.hiddenLogText })")
        if let want = env["A7TETHER_EXPECT_LOOKS"].flatMap(Int.init) {
            check(onMain { looks.all.count } == want, "\(want) looks shown with log LUTs hidden (\(onMain { looks.all.count }), groups: \(onMain { looks.groups.joined(separator: ", ") }))")
        }

        check(wait(20) { cam.shots.count >= 1 }, "a picture to look at")
        onMain { looks.open = true; cam.show(cam.shots[0]) }
        if let path = env["A7TETHER_SNAPSHOT"], let first = onMain({ looks.all.first }) {
            onMain { looks.filter = LookFilter.all; looks.current = first }
            check(wait(10) { cam.shownPhoto != nil && looks.sample != nil }, "samples of the LUTs")
            usleep(1_500_000)
            let file = path.replacingOccurrences(of: ".png", with: "-strip.png")
            let ok: Bool = onMain {
                guard let v = NSApp.windows.first(where: { $0.isVisible })?.contentView,
                      let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return false }
                v.cacheDisplay(in: v.bounds, to: rep)
                return (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))) != nil
            }
            check(ok, "strip rendered to \(file)")
            onMain { looks.current = nil }
        }
        return true
    }
}
