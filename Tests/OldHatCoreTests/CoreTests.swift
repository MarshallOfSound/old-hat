import XCTest
@testable import OldHatCore

final class CoreTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func day(_ n: Double) -> Date { t0.addingTimeInterval(n * 86400) }
    func v(_ s: String, _ b: String = "") -> InstalledVersion { .init(short: s, build: b) }

    func testComparison() {
        let cases: [(InstalledVersion, String, String?, Comparison)] = [
            (v("0.0.427"), "0.0.429", nil, .outdated),
            (v("0.0.427"), "0.0.427", nil, .current),
            (v("1.9"), "1.10", nil, .outdated),
            (v("5.0"), "5.0.1", nil, .outdated),
            (v("7.0"), "7.0.0", nil, .current),
            (v("2.0"), "1.9.9", nil, .current),
            (v("7.3.0 (93366)"), "7.3.0.93366", nil, .current),
            (v("16.118", "16.118.26121439"), "16.118.26121439", nil, .current),
            (v("16.117", "16.117.26111000"), "16.118.26121439", nil, .outdated),
            (v("16.118", "1"), "16.118.26121439", nil, .unsure),
            (v("5.2", "88"), "2026.1", nil, .unsure),
            (v("1.0"), "2.0-beta1", nil, .unsure),
            (v("1.4.0", "18457"), "1.4.1", "18500", .outdated),
            (v("1.4.0", "18457"), "1.4.0", "18458", .current),
            (v("2.2.5", "21124"), "2.2.4", "21120", .current),
            (v(""), "1.0", nil, .unsure),
        ]
        for (i, l, b, want) in cases { XCTAssertEqual(compare(i, to: l, build: b), want, "\(i) vs \(l)") }
    }

    func testDeadlineCountsFromOldestMissedRelease() {
        var r = Record(firstSeen: day(0)); r.source = "x"; r.lastChecked = day(0)
        r.learn([Release(version: "1.1")], installed: v("1.0"), now: day(1))
        r.learn([Release(version: "1.2")], installed: v("1.0"), now: day(3))
        XCTAssertEqual(status(r, installed: v("1.0"), graceDays: 3, now: day(3.9)), .due(latest: "1.2", deadline: day(4)))
        XCTAssertEqual(status(r, installed: v("1.0"), graceDays: 3, now: day(4)), .overdue(latest: "1.2", deadline: day(4)))
        // Updating to 1.1 restarts from 1.2's date; updating fully clears it.
        XCTAssertEqual(status(r, installed: v("1.1"), graceDays: 3, now: day(4)), .due(latest: "1.2", deadline: day(6)))
        XCTAssertEqual(status(r, installed: v("1.2"), graceDays: 3, now: day(9)), .current)
    }

    func testOldReleaseStillGetsFullGraceOnFirstRun() {
        var r = Record(firstSeen: day(0)); r.source = "x"; r.lastChecked = day(0)
        r.learn([Release(version: "2.0", published: day(-90))], installed: v("1.0"), now: day(0))
        XCTAssertEqual(status(r, installed: v("1.0"), graceDays: 3, now: day(0)), .due(latest: "2.0", deadline: day(3)))
    }

    func testPulledReleaseIsNotRequired() {
        var r = Record(firstSeen: day(0)); r.source = "x"; r.lastChecked = day(0)
        r.learn([Release(version: "1.2")], installed: v("1.0"), now: day(0))
        r.learn([Release(version: "1.1")], installed: v("1.0"), now: day(1))
        XCTAssertEqual(r.seen.map(\.release.version), ["1.1"])
    }

    func testBlocking() {
        let o = Status.overdue(latest: "2", deadline: day(0)), d = Status.due(latest: "2", deadline: day(2))
        XCTAssertTrue(shouldBlock(o, mode: .block, passUntil: nil, now: day(1)))
        XCTAssertTrue(shouldBlock(o, mode: .block, passUntil: day(0.5), now: day(1)))
        XCTAssertFalse(shouldBlock(o, mode: .block, passUntil: day(1.1), now: day(1)))
        XCTAssertFalse(shouldBlock(o, mode: .warn, passUntil: nil, now: day(1)))
        for s in [d, .unknown, .current] { XCTAssertFalse(shouldBlock(s, mode: .block, passUntil: nil, now: day(1))) }
    }

    func testSparkle() {
        let xml = """
        <rss xmlns:sparkle="http://x"><channel>
        <item><pubDate>Fri, 23 Oct 2026 01:44:19 -0700</pubDate><sparkle:version>21124</sparkle:version><sparkle:shortVersionString>2.2.5</sparkle:shortVersionString>
          <enclosure url="a"/><sparkle:deltas><enclosure sparkle:version="999"/></sparkle:deltas></item>
        <item><sparkle:channel>beta</sparkle:channel><sparkle:version>30000</sparkle:version></item>
        <item><sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion><sparkle:version>40000</sparkle:version></item>
        <item><enclosure url="b" sparkle:version="20000" sparkle:shortVersionString="2.0"/></item>
        </channel></rss>
        """
        let r = Feeds.sparkle(Data(xml.utf8), os: [27, 3, 1])
        XCTAssertEqual(r.map(\.version), ["2.2.5", "2.0"])
        XCTAssertNotNil(r[0].published)
    }

    func testOtherFeeds() {
        XCTAssertEqual(Feeds.json(Data(#"{"a":[{"v":"1.2"}]}"#.utf8), path: [.key("a"), .index(0), .key("v")]), "1.2")
        XCTAssertNil(Feeds.json(Data("[]".utf8), path: [.index(0)]))
        XCTAssertEqual(Feeds.electron("version: 7.48.0\nreleaseDate: '2026-12-01T00:00:00.000Z'")?.version, "7.48.0")
        XCTAssertEqual(Feeds.scan("x-1.9.dmg x-1.10.dmg", regex: #"x-(\d+(?:\.\d+)+)\.dmg"#), "1.10")
        XCTAssertEqual(Feeds.scan("[0,0,429]", regex: #"\[(\d+,\d+,\d+)\]"#), "0.0.429")
    }

    func testLauncherUsesItsManagedCopy() {
        XCTAssertEqual(effectiveVersion(v("0.0.427"), copies: ["0.0.429", "2.0.101989"]).short, "0.0.429")
        XCTAssertEqual(effectiveVersion(v("0.0.427"), copies: ["2.0.101989"]).short, "0.0.427")
        XCTAssertEqual(effectiveVersion(v("0.0.430"), copies: ["0.0.429"]).short, "0.0.430")
        XCTAssertEqual(effectiveVersion(v("1.0"), copies: []).short, "1.0")
    }

    func testPicksTheRightArchive() {
        let l = ["https://a/App-2.0-x64.zip", "https://a/App-2.0-arm64.zip", "https://a/App-1.9-arm64.zip", "https://a/App-2.0-win32.zip"]
        XCTAssertEqual(Feeds.pick(l, version: "2.0", arm: true), l[1])
        XCTAssertEqual(Feeds.pick(l, version: "2.0", arm: false), l[0])
        XCTAssertNil(Feeds.pick(["https://a/App-1.8.zip", "https://a/App-1.9.zip"], version: "2.0", arm: true))
        XCTAssertEqual(Feeds.pick(["https://a/darwin/App.zip"], version: "2.0", arm: true), "https://a/darwin/App.zip")
        XCTAssertEqual(Feeds.electron("version: 2.0\nfiles:\n  - url: App-2.0-x64.zip\n  - url: App-2.0-arm64.dmg")?.download?.hasPrefix("App-2.0"), true)
        XCTAssertEqual(Feeds.links(in: #"{"url":"https://a/b.zip","x":"https://a/b.txt"}"#), ["https://a/b.zip"])
    }

    func testPrefersArchivesOverPackages() {
        XCTAssertEqual(Feeds.pick(["https://a/App-2.0.pkg", "https://a/App-2.0.dmg"], version: "2.0", arm: true), "https://a/App-2.0.dmg")
        XCTAssertEqual(Feeds.pick(["https://a/App-2.0.pkg"], version: "2.0", arm: true), "https://a/App-2.0.pkg")
    }

    func testSofaStaysOnTheInstalledMajor() throws {
        let d = Data(#"{"OSVersions":[{"SecurityReleases":[{"ProductVersion":"27.3.1","ReleaseDate":"2026-12-21T00:00:00Z","ReleaseType":"OS","ActivelyExploitedCVEs":[]},{"ProductVersion":"27.3","ReleaseDate":"2026-12-14T00:00:00Z","ActivelyExploitedCVEs":["CVE-1"]}]},{"SecurityReleases":[{"ProductVersion":"26.7.5"}]}]}"#.utf8)
        let r = try Feeds.sofa(d, major: 27)
        XCTAssertEqual(r.map(\.version), ["27.3.1", "27.3"])
        XCTAssertEqual(r[1].exploited, true); XCTAssertNil(r[0].exploited); XCTAssertNotNil(r[0].published)
        XCTAssertEqual(try Feeds.sofa(d, major: 26).map(\.version), ["26.7.5"])
        for old in ["27.0", "27.2.1", "27.3"] { XCTAssertEqual(compare(v(old, ""), to: "27.3.1", build: nil), .outdated, old) }
        XCTAssertEqual(compare(v("27.3.1", ""), to: "27.3.1", build: nil), .current)
        XCTAssertEqual(compare(v("27.4", ""), to: "27.3.1", build: nil), .current)
    }

    func testCatalogMatching() {
        func s(_ id: String, _ app: String, _ ids: [String]) -> Source { Source(id: id, name: id, apps: [app], bundleIDs: ids, kind: .json, url: "https://x") }
        let c = Catalog([s("snitch", "Snitch.app", ["a.snitch"]), s("snitch@6", "Snitch.app", ["a.snitch"]),
                         s("foo", "Notes.app", []), s("bar", "Notes.app", []), s("solo", "Solo.app", ["real.solo"])])
        XCTAssertEqual(c.match(bundleID: "a.snitch", fileName: "Snitch.app", major: 7)?.id, "snitch")
        XCTAssertEqual(c.match(bundleID: "a.snitch", fileName: "Snitch.app", major: 6)?.id, "snitch@6")
        XCTAssertNil(c.match(bundleID: "z", fileName: "Notes.app", major: 1), "ambiguous name")
        XCTAssertNil(c.match(bundleID: "impostor", fileName: "Solo.app", major: 1), "wrong bundle ID")
    }

    func testLaunchAgents() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func write(_ job: [String: Any]) throws { try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: dir.appending(path: "a.plist")) }
        let app = URL(filePath: "/Applications/A.app")
        func starts() -> Bool { LaunchAgents.starts(executable: app.appending(path: "Contents/MacOS/A"), bundle: app, in: [dir]) }
        XCTAssertFalse(starts())
        try write(["ProgramArguments": ["/Applications/A.app/Contents/MacOS/A", "--x"]]); XCTAssertTrue(starts())
        try write(["Program": "/Applications/A.app/Contents/MacOS/A"]); XCTAssertTrue(starts())
        try write(["BundleProgram": "Contents/MacOS/A"]); XCTAssertTrue(starts())
        try write(["ProgramArguments": ["/Applications/A.app/Contents/MacOS/helper"]]); XCTAssertFalse(starts(), "a helper isn't the app")
    }

    func testReleaseNumbers() {
        let order = ["1.0.0-alpha", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0", "1.0.1", "1.2.0", "1.10.0", "2.0.0-beta.1", "2.0.0"].compactMap(ReleaseNumber.init)
        XCTAssertEqual(order.count, 10)
        XCTAssertEqual(order.shuffled().sorted(), order)
        XCTAssertEqual(ReleaseNumber("v1.2.3-beta.4")?.description, "1.2.3-beta.4")
        for bad in ["1.2", "1.2.3.4", "latest", "1.2.3-", "1.2.3 beta", ""] { XCTAssertNil(ReleaseNumber(bad), bad) }
    }

    func testSelfUpdateChoice() throws {
        func item(_ tag: String, pre: Bool = false, draft: Bool = false, repo: String = "o/r", file: String = "update.json") -> String {
            #"{"tag_name":"\#(tag)","draft":\#(draft),"prerelease":\#(pre),"assets":[{"name":"\#(file)","browser_download_url":"https://github.com/\#(repo)/releases/download/\#(tag)/\#(file)"}]}"#
        }
        func pick(_ items: [String], from: String, betas: Bool = false) throws -> String? {
            try SelfUpdate.newest(in: Data("[\(items.joined(separator: ","))]".utf8), downloads: "https://github.com/o/r/releases/download/", after: ReleaseNumber(from)!, betas: betas)?.version.description
        }
        let all = [item("v1.1.0-beta.1", pre: true), item("v1.0.1"), item("v1.0.0"), item("v9.0.0", draft: true), item("nightly")]
        XCTAssertEqual(try pick(all, from: "1.0.0"), "1.0.1")
        XCTAssertEqual(try pick(all, from: "1.0.0", betas: true), "1.1.0-beta.1")
        XCTAssertNil(try pick(all, from: "1.0.1"))
        XCTAssertNil(try pick(all, from: "1.1.0-beta.1"), "leaving the beta never downgrades")
        XCTAssertEqual(try pick([item("v1.1.0")], from: "1.1.0-beta.1"), "1.1.0", "a beta moves on to the finished version")
        XCTAssertNil(try pick([item("v2.0.0", repo: "evil/r")], from: "1.0.0"), "another repository's file")
        XCTAssertNil(try pick([item("v2.0.0", file: "OldHat.zip")], from: "1.0.0"), "nothing for Squirrel to read")
    }
}
