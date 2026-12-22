import Foundation

/// A7TETHER_SELFTEST=update with A7TETHER_UPDATE_URL=<dir>/releases.json, written by dev/selftest.sh: a newer pre-release,
/// a draft that is newer still, the running version and tags that are no version. The test writes its other lists
/// into the same folder. GitHub is never asked.
enum UpdateSelfTest {
    static func run(_ cam: Camera, check: (Bool, String) -> Void, wait: (Double, () -> Bool) -> Bool, picture: (String) -> Void) {
        func onMain<T>(_ f: () -> T) -> T { DispatchQueue.main.sync(execute: f) }
        let u = UpdateCheck.shared
        let launchFeed = onMain { u.feed }
        let dir = launchFeed.deletingLastPathComponent()
        func bump(_ n: Int) -> String {
            var v = UpdateCheck.current
            while v.count < 3 { v.append(0) }
            v[v.count - 1] += n
            return "v" + v.map(String.init).joined(separator: ".")
        }
        let next = bump(1), later = bump(2), same = "v" + UpdateCheck.currentText
        func release(_ tag: String, draft: Bool = false) -> String {
            "{\"tag_name\": \"\(tag)\", \"draft\": \(draft), \"prerelease\": true, \"html_url\": \"https://github.com/jcskoedt/open-tether/releases/tag/\(tag)\"}"
        }
        func feed(_ name: String, _ body: String) -> URL {
            let f = dir.appendingPathComponent(name)
            try? body.write(to: f, atomically: true, encoding: .utf8)
            return f
        }
        func list(_ tags: String...) -> String { "[" + tags.map { release($0) }.joined(separator: ", ") + "]" }
        func dayAgo() { onMain { prefs.set(Date().addingTimeInterval(-UpdateCheck.day - 60), forKey: UpdateCheck.lastKey) } }
        /// One check against url (the daily one, a day after the last, unless manual). True when it has finished.
        func ask(_ url: URL, manual: Bool = false) -> Bool {
            let n = onMain { u.requests }
            if !manual { dayAgo() }
            onMain { u.feed = url; if manual { u.checkNow() } else { u.checkIfDue() } }
            return wait(12) { u.requests == n + 1 && !u.busy }
        }
        func shown() -> String { onMain { u.available?.tag ?? "nothing" } }

        // At launch: the newest real release, not the draft, with its own page.
        check(wait(15) { u.available != nil }, "launch: \(next) found in the local list (\(shown()))")
        check(shown() == next, "launch: the draft v99.0.0 and the tags that are no version are left out (\(shown()))")
        check(onMain { u.available?.page.absoluteString } == "https://github.com/jcskoedt/open-tether/releases/tag/\(next)",
              "the note links to that release's page (\(onMain { u.available?.page.absoluteString ?? "-" }))")
        check(onMain { u.requests == 1 && u.timerRunning }, "asked once at launch, daily timer running")

        // Once a day.
        onMain { u.checkIfDue() }
        onMain { u.checkIfDue(now: Date().addingTimeInterval(23 * 60 * 60)) }
        usleep(300_000)
        check(onMain { u.requests } == 1, "once a day: not again right after, nor 23 hours later")
        check(ask(launchFeed) && shown() == next, "a day later it asks again (\(onMain { u.requests }) requests)")

        // Reading and comparing.
        let p = UpdateCheck.parse
        check(UpdateCheck.less(p("v0.9.9")!, p("v0.9.10")!) && !UpdateCheck.less(p("1.0")!, p("v1.0.0")!) && !UpdateCheck.less(p("v1.0.0")!, p("1.0")!),
              "versions compared number by number (0.9.10 is newer than 0.9.9, 1.0 = 1.0.0)")
        check(["nightly", "v1.2.x", "v-1", "v+1", "", "v1..2", "1.2.3.4.5"].allSatisfy { p($0) == nil }, "tags that are no version are ignored")
        let one = Data(list(next).utf8)
        check(UpdateCheck.read(status: 403, data: one) == nil && UpdateCheck.read(status: 429, data: one) == nil
              && UpdateCheck.read(status: 200, data: one)?.first?.tag == next, "403 and 429 (rate limit) count as no answer")
        check(UpdateCheck.page("https://evil.example/x") == UpdateCheck.releasesPage, "only pages on github.com are opened")
        let r = UpdateCheck.request(UpdateCheck.githubURL)
        check(r.value(forHTTPHeaderField: "User-Agent") == "OpenTether/\(UpdateCheck.currentText)" && r.value(forHTTPHeaderField: "Authorization") == nil
              && !r.httpShouldHandleCookies && r.timeoutInterval == 10 && r.httpMethod == "GET" && r.httpBody == nil,
              "request: GET, User-Agent OpenTether/\(UpdateCheck.currentText), no token, no cookies, no body, 10 s")

        // Same or older version: nothing.
        check(ask(feed("same.json", list(same))) && shown() == "nothing", "same version: no note")
        check(ask(feed("older.json", list("v0.0.1", same))) && shown() == "nothing", "older version: no note")

        // Automatic check off: nothing is asked.
        onMain { prefs.set(false, forKey: UpdateCheck.autoKey) }
        dayAgo()
        let before = onMain { u.requests }
        onMain { u.feed = launchFeed; u.checkIfDue() }
        usleep(500_000)
        check(onMain { u.requests == before && u.available == nil }, "automatic check off: nothing asked")
        onMain { prefs.removeObject(forKey: UpdateCheck.autoKey) }

        // "Ikke nu" hides this version, a later one shows again.
        check(ask(launchFeed) && shown() == next, "note back for \(next)")
        onMain { u.dismiss() }
        check(shown() == "nothing" && onMain { prefs.string(forKey: UpdateCheck.skippedKey) } == next, "Ikke nu hides the note")
        check(ask(launchFeed) && shown() == "nothing", "Ikke nu: \(next) stays hidden at the next daily check")
        check(ask(feed("later.json", list(next, later))) && shown() == later, "a later version (\(later)) shows again")

        // Broken answers are silent, and the next try is a day later.
        let t0 = Date()
        for (name, url) in [("broken JSON", feed("broken.json", "[{\"tag_name\": ")), ("an error object", feed("limit.json", "{\"message\": \"API rate limit exceeded\"}")),
                            ("a missing file", dir.appendingPathComponent("missing.json")), ("an unreachable server", URL(string: "http://127.0.0.1:9/releases")!)] {
            check(ask(url) && shown() == later && onMain { u.note.isEmpty }, "\(name): silent, the note stays as it was")
        }
        check(Date().timeIntervalSince(t0) < 10, "no answer never holds anything up (\(String(format: "%.1f", Date().timeIntervalSince(t0))) s for four)")
        let last = onMain { prefs.object(forKey: UpdateCheck.lastKey) as? Date } ?? .distantPast
        check(Date().timeIntervalSince(last) < 15, "a failed try also counts as today's check")

        // "Søg efter ny version…" says what it found.
        check(ask(feed("same.json", list(same)), manual: true) && onMain { u.note.hasPrefix("Du har den nyeste version") }, "menu: \"\(onMain { u.note })\"")
        check(ask(URL(string: "http://127.0.0.1:9/releases")!, manual: true) && onMain { u.note.hasPrefix("Kunne ikke nå GitHub") }, "menu, no answer: \"\(onMain { u.note })\"")
        onMain { prefs.set(later, forKey: UpdateCheck.skippedKey) }
        check(ask(feed("later.json", list(next, later)), manual: true) && shown() == later && onMain { u.note.isEmpty },
              "menu shows \(later) even after Ikke nu")
        check(onMain { u.requests } == 14, "every check above asked exactly once (\(onMain { u.requests }))")
        // Left showing for the window snapshot.
    }
}
