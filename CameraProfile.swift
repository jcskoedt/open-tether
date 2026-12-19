// What the app has learned about each camera model: which helper it uses, what works, and the settings it offers.
// One JSON file per model in ~/Library/Application Support/Open Tether/Kameraer/, or A7 Tether/Kameraer/ if that is already there (A7TETHER_PROFILES for tests).
// The "Kamera" sheet shows it in plain Danish.
import SwiftUI
import AppKit

/// The camera gphoto2 --auto-detect sees.
struct FoundCamera {
    let model: String
    let port: String

    /// From the table gphoto2 --auto-detect prints: "Sony Alpha-A7 II (Control)     usb:020,007".
    /// Memory card readers (disk:) are not cameras, nor are iPhones and iPads (gphoto2 lists them too, as camlive skips them).
    /// An A7 II wins over other cameras, so it always gets its own helper; else the first camera.
    init?(autoDetect text: String) {
        var table = false
        var rows: [FoundCamera] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("---") { table = true; continue }
            guard table, let cut = line.range(of: " ", options: .backwards) else { continue }
            let port = String(line[cut.upperBound...])
            let model = line[..<cut.lowerBound].trimmingCharacters(in: .whitespaces)
            guard port.contains(":"), !port.hasPrefix("disk:"), !model.isEmpty, !Self.isPhone(model) else { continue }
            rows.append(FoundCamera(model: model, port: port))
        }
        guard let pick = rows.first(where: \.isA7II) ?? rows.first else { return nil }
        self = pick
    }

    init(model: String, port: String) {
        self.model = model
        self.port = port
    }

    static func isPhone(_ model: String) -> Bool {
        model.lowercased().hasPrefix("apple") || model.range(of: "iPhone|iPad", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The A7 II has its own fast helper, a7live. "A7 III" and "A7R II" are other cameras.
    var isA7II: Bool {
        model.contains("ILCE-7M2") || model.range(of: "A7 ?II(?!I)", options: .regularExpression) != nil
    }

    var connection: String {
        if port.hasPrefix("usb") { return "USB" }
        if port.hasPrefix("ptpip") || port.hasPrefix("ip") { return "Wi-Fi" }
        return port
    }
}

/// A setting as the camera reported it.
struct ProfileSetting: Codable, Equatable {
    var current: String
    var choices: [String]
    var readonly: Bool
}

struct CameraProfile: Codable, Equatable {
    static let fastSony = "hurtig Sony"
    static let general = "generel"

    var model: String
    /// fastSony (a7live) or general (camlive).
    var helper: String
    var connection: String
    var firstSeen: Date
    var lastSeen: Date
    var settings: [String: ProfileSetting] = [:]
    /// "ok" or "none"; nil until tested.
    var liveView: String?
    var fps: Double?
    var liveViewReason: String?
    /// True once a picture from this camera has been saved.
    var shutterTested = false
}

extension CameraProfile {
    /// Without gphoto2's "(Control)" and the like.
    var shownModel: String {
        model.replacingOccurrences(of: "\\s*\\([^)]*\\)$", with: "", options: .regularExpression)
    }

    var liveViewText: String {
        switch liveView {
        case "ok": return "virker (" + String(format: "%.1f", fps ?? 0).replacingOccurrences(of: ".", with: ",") + " billeder/sek.)"
        case "none": return "virker ikke" + ((liveViewReason ?? "").isEmpty ? "" : " (\(liveViewReason!))")
        default: return "testes…"
        }
    }

    func has(_ key: String) -> Bool { settings[key]?.choices.isEmpty == false }

    /// "100 til 12800, Auto": the camera's own choices, numbers as a range.
    func range(_ key: String) -> String {
        guard let s = settings[key], !s.choices.isEmpty else { return "kan ikke styres fra Mac'en" }
        let numbers = s.choices.filter { $0.contains(where: \.isNumber) }
        var parts = s.choices.filter { !$0.contains(where: \.isNumber) }.map { shownSetting(key, $0) }
        if let a = numbers.first, let b = numbers.last {
            parts.insert(a == b ? shownSetting(key, a) : shownSetting(key, a) + " til " + shownSetting(key, b), at: 0)
        }
        return parts.joined(separator: ", ")
    }

    /// "9 valg: Auto, Dagslys, ..."
    func list(_ key: String) -> String {
        guard let s = settings[key], !s.choices.isEmpty else { return "kan ikke styres fra Mac'en" }
        return "\(s.choices.count) valg: " + s.choices.prefix(5).map(shownValue).joined(separator: ", ") + (s.choices.count > 5 ? " …" : "")
    }

    /// The drive mode's choices that take a series of pictures.
    var series: [String] {
        (settings["capturemode"]?.choices ?? []).filter { c in ["cont", "burst", "serie"].contains { c.lowercased().contains($0) } }
    }

    var seriesText: String {
        guard has("capturemode") else { return "kan ikke styres fra Mac'en" }
        return series.isEmpty ? "ikke fundet" : series.map(shownValue).joined(separator: ", ")
    }
}

enum Profiles {
    static let folder: URL = {
        if let dir = env["A7TETHER_PROFILES"] { return URL(fileURLWithPath: dir, isDirectory: true) }
        // Self-tests never touch the user's own profiles.
        if env["A7TETHER_SELFTEST"] != nil {
            return FileManager.default.temporaryDirectory.appendingPathComponent("Open Tether test-kameraer", isDirectory: true)
        }
        let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appFolder(in: support).appendingPathComponent("Kameraer", isDirectory: true)
    }()

    static func file(_ model: String) -> URL {
        let safe = String(model.map { $0.isLetter || $0.isNumber || " -_.()".contains($0) ? $0 : "_" })
        return folder.appendingPathComponent(safe.trimmingCharacters(in: .whitespaces) + ".json")
    }

    static func load(_ model: String) -> CameraProfile? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: file(model))).flatMap { try? d.decode(CameraProfile.self, from: $0) }
    }

    static func save(_ p: CameraProfile) {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        guard let data = try? e.encode(p) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: file(p.model), options: .atomic)
    }
}

/// Opened by clicking the camera's name at the bottom of the window.
struct CameraSheet: View {
    @ObservedObject var cam: Camera

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let p = cam.profile {
                Text(p.shownModel).font(.title2.bold())
                Text("Forbindelse: \(p.connection), " + (p.helper == CameraProfile.fastSony ? "hurtig Sony-forbindelse" : "generel forbindelse (alle mærker)"))
                    .foregroundColor(.secondary)
                Divider()
                Text("Hvad virker").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 7) {
                    row("Live view", p.liveViewText, ok: p.liveView.map { $0 == "ok" })
                    row("Udløser", p.shutterTested ? "virker" : "ikke prøvet endnu. Tag et billede.", ok: p.shutterTested ? true : nil)
                    row("ISO", p.range("iso"), ok: p.has("iso"))
                    row("Tid", p.range("shutterspeed"), ok: p.has("shutterspeed"))
                    row("Blænde", p.range("f-number"), ok: p.has("f-number"))
                    row("Hvidbalance", p.list("whitebalance"), ok: p.has("whitebalance"))
                    row("Serie", p.seriesText, ok: !p.series.isEmpty)
                }
                Divider()
                Text("Først set \(Self.date(p.firstSeen)), sidst set \(Self.date(p.lastSeen)). Appen husker kameraet til næste gang.")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Intet kamera endnu").font(.title2.bold())
                Text("Tilslut og tænd kameraet. Første gang tester appen selv, hvad det kan.").foregroundColor(.secondary)
            }
            HStack {
                Button("Test kameraet igen") { cam.retest() }
                    .disabled(cam.profile == nil || cam.busy)
                    .help("Starter forbindelsen forfra og tester live view og indstillinger igen")
                Spacer()
                Button("Luk") { Page.shared.cameraSheet = false }.keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 520, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ name: String, _ value: String, ok: Bool?) -> some View {
        GridRow {
            Image(systemName: ok == true ? "checkmark.circle.fill" : ok == false ? "xmark.circle.fill" : "circle.dashed")
                .foregroundColor(ok == true ? .green : ok == false ? .red : .secondary)
            Text(name).bold()
            Text(value).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private static func date(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "da_DK")
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: d)
    }
}
