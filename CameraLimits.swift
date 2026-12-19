// What this camera and the lens on it can do, so the menus only offer values that work.
import Foundation
import ImageIO

enum Limits {
    /// The A7 II's own range. Measured: the wheel goes from ISO 100 straight to auto, and stops at 25600.
    static let iso = ["Auto ISO"] + [100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600, 2000, 2500, 3200, 4000,
                                     5000, 6400, 8000, 10000, 12800, 16000, 20000, 25600].map(String.init)
    static let shutter = ["30", "25", "20", "15", "13", "10", "8", "6", "5", "4", "32/10", "25/10", "2", "16/10", "13/10", "1",
                          "8/10", "6/10", "5/10", "4/10"]
        + [3, 4, 5, 6, 8, 10, 13, 15, 20, 25, 30, 40, 50, 60, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250,
           1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000].map { "1/\($0)" }
    static let stops: [Double] = [1, 1.1, 1.2, 1.4, 1.6, 1.8, 2, 2.2, 2.5, 2.8, 3.2, 3.5, 4, 4.5, 5, 5.6, 6.3, 7.1, 8, 9, 10, 11, 13,
                                  14, 16, 18, 20, 22, 25, 29, 32, 36]
    /// The camera's own codes for settings it takes directly.
    static let drive: [(String, Int)] = [("Single Shot", 1), ("Continuous Low Speed", 0x8012), ("Burst", 2)]
    static let whiteBalance: [(String, Int)] = [
        ("Automatic", 2), ("Daylight", 4), ("Shade", 0x8011), ("Cloudy", 0x8010), ("Tungsten", 6),
        ("Fluorescent: Warm White", 0x8001), ("Fluorescent: Cold White", 0x8002), ("Fluorescent: Day White", 0x8003),
        ("Fluorescent: Daylight", 0x8004), ("Flash", 7), ("Underwater: Auto", 0x8030), ("Choose Color Temperature", 0x8012),
        ("Preset 1", 0x8020), ("Preset 2", 0x8021), ("Preset 3", 0x8022),
    ]

    static func fText(_ f: Double) -> String { "f/" + String(format: "%g", f) }
    static func fNumber(_ text: String) -> Double { Double(text.dropFirst(2)) ?? 0 }

    /// Program on the mode dial: M, A, S, P (also in movie mode), or "Auto" for the automatic ones.
    static func program(_ code: Int) -> String {
        switch code {
        case 1, 0x8053: return "M"
        case 2, 0x8050: return "P"
        case 3, 0x8051: return "A"
        case 4, 0x8052: return "S"
        default: return "Auto"
        }
    }

    /// Why a setting cannot be changed in this program, or nil if it can.
    static func locked(_ setting: String, program: String) -> String? {
        switch (setting, program) {
        case ("iso", "Auto"), ("shutterspeed", "Auto"), ("f-number", "Auto"): return "Kameraet styrer det selv i automatik. Drej programhjulet til M."
        case ("shutterspeed", "P"), ("shutterspeed", "A"): return "Kameraet vælger selv tiden i program \(program). Drej programhjulet til M eller S."
        case ("f-number", "P"), ("f-number", "S"): return "Kameraet vælger selv blænden i program \(program). Drej programhjulet til M eller A."
        default: return nil
        }
    }
}

/// The lens's widest and narrowest aperture.
struct Lens: Equatable {
    var name: String
    var wide: Double
    var narrow: Double

    /// From a picture taken with it. The file tells the widest aperture; f/22 is usual for the other end, and
    /// is corrected when the camera shows something else.
    init?(picture url: URL) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let spec = (exif[kCGImagePropertyExifLensSpecification] as? [NSNumber])?.map(\.doubleValue),
              spec.count == 4, spec[2] >= 0.9, spec[2] < 40 else { return nil }
        name = exif[kCGImagePropertyExifLensModel] as? String ?? "Objektiv"
        wide = spec[2]
        narrow = (prefs.dictionary(forKey: "lensNarrow") as? [String: Double])?[name] ?? 22
    }

    var stops: [Double] { Limits.stops.filter { $0 >= wide * 0.97 && $0 <= narrow * 1.03 } }

    func remember() {
        var all = (prefs.dictionary(forKey: "lensNarrow") as? [String: Double]) ?? [:]
        all[name] = narrow
        prefs.set(all, forKey: "lensNarrow")
    }
}
