import XCTest
@testable import LaunchRules

final class LaunchRulesTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let path = "/Applications/Example.app/Contents/MacOS/Example"
    func rule(_ path: String? = nil, app: String = "com.example.app", hash: Set<String> = ["aa"], from: Double = -10, pass: Double? = nil) -> LaunchRule {
        LaunchRule(app: app, executable: path ?? self.path, cdhashes: hash, from: now + from, exceptUntil: pass.map { now + $0 })
    }
    func book(_ r: LaunchRule, user: UInt32 = 501) throws -> RuleBook { var b = RuleBook(); try b.replace([r], for: user); return b }
    func blocks(_ b: RuleBook, _ path: String? = nil, hash: String = "aa", user: UInt32 = 501) -> Bool {
        b.blocking(executable: path ?? self.path, cdhash: hash, user: user, now: now) != nil
    }

    func testBlocksOnlyTheExactOutdatedBuild() throws {
        let b = try book(rule())
        XCTAssertTrue(blocks(b))
        XCTAssertFalse(blocks(b, hash: "bb"), "an updated copy opens straight away")
        XCTAssertFalse(blocks(b, "/Applications/Other.app/Contents/MacOS/Other"))
        XCTAssertFalse(blocks(b, user: 502), "another user's rules don't apply")
    }

    func testDeadlineAndPass() throws {
        XCTAssertFalse(blocks(try book(rule(from: 1))), "not yet due")
        XCTAssertTrue(blocks(try book(rule(from: 0))))
        XCTAssertFalse(blocks(try book(rule(pass: 60))), "open to update")
        XCTAssertTrue(blocks(try book(rule(pass: 0))), "the pass has run out")
    }

    func testRefusesRulesThatCouldHarmTheMac() {
        for bad in ["/System/Applications/Mail.app/Contents/MacOS/Mail", "/usr/bin/login", "/bin/zsh", "relative.app/Contents/MacOS/x",
                    "/Applications/X.app/Contents/MacOS/../../../../../bin/sh", "/usr/libexec/x.app/Contents/MacOS/x", "/Applications/tool"] {
            var b = RuleBook()
            XCTAssertThrowsError(try b.replace([rule(bad)], for: 501), bad)
            XCTAssertTrue(b.executables.isEmpty)
        }
        var b = RuleBook()
        XCTAssertThrowsError(try b.replace([rule(app: "com.apple.finder")], for: 501))
        XCTAssertThrowsError(try b.replace([rule(hash: [])], for: 501))
        XCTAssertThrowsError(try b.replace(Array(repeating: rule(), count: RuleBook.maxRules + 1), for: 501))
    }

    func testABadListLeavesTheOldOneInForce() throws {
        var b = try book(rule())
        XCTAssertThrowsError(try b.replace([rule("/bin/zsh")], for: 501))
        XCTAssertTrue(blocks(b))
    }

    func testReplacingAndSaving() throws {
        var b = try book(rule())
        try b.replace([rule("/Applications/B.app/Contents/MacOS/B")], for: 502)
        try b.replace([], for: 501)
        XCTAssertEqual(b.executables, ["/Applications/B.app/Contents/MacOS/B"])
        XCTAssertEqual(try JSONDecoder().decode(RuleBook.self, from: JSONEncoder().encode(b)), b)
    }

    /// Compares with what `codesign` reports for each architecture. Apple's own apps are arm64e and Intel.
    func testBuildHashesCoverEveryArchitecture() throws {
        let app = URL(filePath: "/System/Applications/TextEdit.app")
        let found = Blocker.buildHashes(app)
        for arch in ["arm64e", "x86_64"] {
            let p = Process(), out = Pipe()
            p.executableURL = URL(filePath: "/usr/bin/codesign"); p.arguments = ["-dvvv", "-a", arch, app.path]; p.standardError = out
            try p.run()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            guard let hash = text.split(separator: "\n").first(where: { $0.hasPrefix("CDHash=") })?.dropFirst(7) else { continue } // no such version
            XCTAssertTrue(found.contains(String(hash)), arch)
        }
        XCTAssertFalse(found.isEmpty)
    }
}
