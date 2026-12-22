import AppKit
import SwiftUI

/// "Ny version": at most once a day the app asks GitHub's public list of releases for the newest version number.
/// The request is a plain GET with User-Agent "OpenTether/<version>": no token, no cookies, nothing about the user or the Mac.
/// It never downloads or installs anything. The note only opens the release page in the browser.
/// No network, a refusal (403/429), a timeout or odd JSON: nothing is shown, and the next try is a day later.
/// Self-tests and test runs never ask: only when A7TETHER_UPDATE_URL points the check at a local file or URL.
final class UpdateCheck: ObservableObject {
    static let shared = UpdateCheck()
    static let githubURL = URL(string: "https://api.github.com/repos/jcskoedt/open-tether/releases")!
    static let releasesPage = URL(string: "https://github.com/jcskoedt/open-tether/releases")!
    static let day: TimeInterval = 24 * 60 * 60
    static let autoKey = "updateAuto", lastKey = "updateLastCheck", skippedKey = "updateSkipped"

    struct Release: Equatable {
        let tag: String
        let version: [Int]
        let page: URL
        /// "0.9.4" for the tag "v0.9.4".
        var shown: String { tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag }
    }

    /// A newer version than this one, not hidden with "Ikke nu".
    @Published private(set) var available: Release?
    /// The answer to "Søg efter ny version…", hidden again after a while.
    @Published private(set) var note = ""
    @Published private(set) var busy = false
    /// How many times the list was asked for: the self-tests check that it stays 0 when they do not ask.
    private(set) var requests = 0
    var feed: URL
    private var timer: Timer?
    private var noteHide: DispatchWorkItem?

    /// Ephemeral: no cookies, no cache, nothing kept between checks.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        c.timeoutIntervalForResource = 10
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.urlCache = nil
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    init() {
        if let s = env["A7TETHER_UPDATE_URL"], !s.isEmpty {
            feed = s.hasPrefix("/") ? URL(fileURLWithPath: s) : URL(string: s) ?? Self.githubURL
        } else {
            feed = Self.githubURL
        }
    }

    /// Off in self-tests and A7TETHER_TESTPREFS runs, unless the test points the check somewhere with A7TETHER_UPDATE_URL.
    static var allowed: Bool {
        env["A7TETHER_UPDATE_URL"] != nil || (env["A7TETHER_SELFTEST"] == nil && env["A7TETHER_TESTPREFS"] == nil)
    }
    static var currentText: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    static var current: [Int] { parse(currentText) ?? [0] }
    var automatic: Bool { prefs.object(forKey: Self.autoKey) as? Bool ?? true }
    var timerRunning: Bool { timer != nil }

    /// At launch, and every hour after it, so a Mac that is left on also gets the daily check.
    func start() {
        guard Self.allowed, timer == nil else { return }
        checkIfDue()
        timer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in self?.checkIfDue() }
    }

    /// The automatic check: only when it is on and a day has passed since the last try (whatever its result).
    func checkIfDue(now: Date = Date()) {
        guard Self.allowed, automatic, !busy else { return }
        if let last = prefs.object(forKey: Self.lastKey) as? Date {
            let since = now.timeIntervalSince(last)
            if since >= 0 && since < Self.day { return }
        }
        run(manual: false)
    }

    /// "Søg efter ny version…": now, and says what it found.
    func checkNow() {
        guard Self.allowed, !busy else { return }
        run(manual: true)
    }

    /// "Gå til GitHub": the release page in the browser. The note comes back at the next daily check.
    func open() {
        guard let r = available else { return }
        NSWorkspace.shared.open(r.page)
        available = nil
    }

    /// "Ikke nu": hidden for this version. A later one shows again.
    func dismiss() {
        guard let r = available else { return }
        prefs.set(r.tag, forKey: Self.skippedKey)
        available = nil
    }

    func clearNote() {
        noteHide?.cancel()
        note = ""
    }

    static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        r.setValue("OpenTether/\(currentText)", forHTTPHeaderField: "User-Agent")
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("en", forHTTPHeaderField: "Accept-Language")  // not the Mac's own language
        r.httpShouldHandleCookies = false
        return r
    }

    private func run(manual: Bool) {
        busy = true
        requests += 1
        prefs.set(Date(), forKey: Self.lastKey)
        if manual { show("Søger efter ny version…", hideAfter: nil) }
        Self.session.dataTask(with: Self.request(feed)) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200  // a file: URL has no status
            let found = error == nil ? Self.read(status: status, data: data ?? Data()) : nil
            DispatchQueue.main.async { self.finish(found, manual: manual) }
        }.resume()
    }

    private func finish(_ found: [Release]?, manual: Bool) {
        busy = false
        guard let found else {
            if manual { show("Kunne ikke nå GitHub. Prøv igen senere.") }
            return
        }
        if let newest = found.max(by: { Self.less($0.version, $1.version) }), Self.less(Self.current, newest.version) {
            available = manual || !skipped(newest) ? newest : nil
            if manual { clearNote() }
        } else {
            available = nil
            if manual { show("Du har den nyeste version (\(Self.currentText)).") }
        }
    }

    private func skipped(_ r: Release) -> Bool {
        guard let s = prefs.string(forKey: Self.skippedKey), let v = Self.parse(s) else { return false }
        return !Self.less(v, r.version)
    }

    private func show(_ text: String, hideAfter seconds: Double? = 8) {
        noteHide?.cancel()
        note = text
        guard let seconds else { return }
        let w = DispatchWorkItem { [weak self] in self?.note = "" }
        noteHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    // MARK: Reading the list (no state, tested directly)

    /// The releases in GitHub's answer, drafts and tags that are no version left out. nil: refused, or not a list.
    static func read(status: Int, data: Data) -> [Release]? {
        guard status == 200, let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        return list.compactMap { r in
            guard (r["draft"] as? Bool) != true, let tag = r["tag_name"] as? String, let v = parse(tag) else { return nil }
            return Release(tag: tag, version: v, page: page(r["html_url"] as? String))
        }
    }

    /// Only a page on github.com is opened; anything else gives the list of releases.
    static func page(_ s: String?) -> URL {
        guard let s, let u = URL(string: s), u.scheme == "https", u.host == "github.com" else { return releasesPage }
        return u
    }

    /// "v0.9.4" and "0.9.4" give [0, 9, 4]. Anything but 1 to 4 whole numbers gives nil.
    static func parse(_ tag: String) -> [Int]? {
        var t = Substring(tag.trimmingCharacters(in: .whitespaces))
        if t.first == "v" || t.first == "V" { t = t.dropFirst() }
        let parts = t.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var out: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 9, p.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(p) else { return nil }
            out.append(n)
        }
        return out
    }

    /// Part by part, missing parts count as 0: 1.0 is the same as 1.0.0, and 0.9.10 is newer than 0.9.9.
    static func less(_ a: [Int], _ b: [Int]) -> Bool {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y }
        }
        return false
    }
}

/// A quiet line at the top of the main window (never in the client window, never a dialog).
struct UpdateBanner: View {
    @ObservedObject private var update = UpdateCheck.shared

    var body: some View {
        if let r = update.available {
            bar {
                Image(systemName: "arrow.down.circle").foregroundColor(.accentColor)
                Text("Open Tether \(r.shown) er klar. Hent den på GitHub.")
                Spacer()
                Button("Gå til GitHub") { update.open() }.help(r.page.absoluteString)
                Button("Ikke nu") { update.dismiss() }.help("Skjul, til der kommer en nyere version")
            }
        } else if !update.note.isEmpty {
            bar {
                Image(systemName: "info.circle").foregroundColor(.secondary)
                Text(update.note)
                Spacer()
                Button("OK") { update.clearNote() }
            }
        }
    }

    private func bar<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 10) { content() }
            .font(.callout)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(0.12), ignoresSafeAreaEdges: [])  // not up under the title bar
    }
}

/// In the app menu, under "Om Open Tether".
struct UpdateCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .appInfo) { UpdateMenuItems() }
    }
}

struct UpdateMenuItems: View {
    @AppStorage(UpdateCheck.autoKey, store: prefs) private var auto = true

    var body: some View {
        Button("Søg efter ny version…") { UpdateCheck.shared.checkNow() }
        Toggle("Søg automatisk efter nye versioner", isOn: Binding(get: { auto }, set: {
            auto = $0
            if $0 { UpdateCheck.shared.checkIfDue() }
        }))
    }
}
