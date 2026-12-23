import Foundation

public enum Comparison: String, Codable { case current, outdated, unsure }

public struct Version: Equatable {
    public let parts: [Int]
    public let isPrerelease: Bool

    /// Reads the leading dotted number, plus a trailing "(1234)" build if present.
    public init?(_ raw: String) {
        guard let r = raw.range(of: #"\d+(?:[.,]\d+)*"#, options: .regularExpression) else { return nil }
        var p = raw[r].split(whereSeparator: { $0 == "." || $0 == "," }).compactMap { Int($0) }
        let rest = raw[r.upperBound...]
        if let b = rest.range(of: #"^\s*\(\d+\)"#, options: .regularExpression),
           let n = Int(rest[b].filter(\.isNumber)) { p.append(n) }
        guard !p.isEmpty else { return nil }
        parts = p
        isPrerelease = raw.range(of: #"(?i)(alpha|beta|nightly|canary|preview|dev|\brc|-rc|\d+[ab]\d+)"#,
                                 options: .regularExpression) != nil
    }

    public static func compare(_ a: [Int], _ b: [Int]) -> Int {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }
}

public struct InstalledVersion: Equatable {
    public let short: String, build: String
    public init(short: String, build: String) { self.short = short; self.build = build }
    public var display: String { short.isEmpty ? build : short }
}

/// Some apps keep a small launcher in Applications and update a separate copy elsewhere (Discord).
/// Returns the newest version among those copies, ignoring ones numbered on a different scheme.
public func effectiveVersion(_ bundle: InstalledVersion, copies: [String]) -> InstalledVersion {
    guard let own = Version(bundle.display) else { return bundle }
    let best = copies.compactMap { s in Version(s).map { (s, $0) } }
        .filter { $0.1.parts.count == own.parts.count && abs($0.1.parts[0] - own.parts[0]) <= 1 }
        .max { Version.compare($0.1.parts, $1.1.parts) < 0 }
    guard let best, Version.compare(own.parts, best.1.parts) < 0 else { return bundle }
    return InstalledVersion(short: best.0, build: best.0)
}

/// Decides whether `installed` is older than a release. Anything ambiguous is `.unsure`,
/// which callers must never block on.
public func compare(_ installed: InstalledVersion, to version: String, build: String?) -> Comparison {
    guard let latest = Version(version) else { return .unsure }
    let short = Version(installed.short), own = Version(installed.build)

    // Same marketing version: a re-spun build isn't worth locking anyone out for.
    if let short, Version.compare(short.parts, latest.parts) == 0 { return .current }

    // Sparkle's own rule: feed build vs CFBundleVersion.
    if let b = build.flatMap(Version.init), let own, sameScale(own.parts, b.parts) {
        return Version.compare(own.parts, b.parts) < 0 ? .outdated : .current
    }
    let candidates = [short, own].compactMap { $0 }
    if candidates.contains(where: { Version.compare($0.parts, latest.parts) == 0 }) { return .current }
    if latest.isPrerelease { return .unsure }
    guard let mine = candidates.first(where: { $0.parts.count == latest.parts.count && sameScale($0.parts, latest.parts) })
            ?? short ?? own else { return .unsure }
    guard sameScale(mine.parts, latest.parts), abs(mine.parts.count - latest.parts.count) <= 1 else { return .unsure }
    // "16.118" vs "16.118.26121439": the extra part is a build number, not a newer version.
    let n = min(mine.parts.count, latest.parts.count)
    if mine.parts.prefix(n) == latest.parts.prefix(n),
       (mine.parts.dropFirst(n) + latest.parts.dropFirst(n)).contains(where: { $0 >= 1000 }) { return .unsure }
    return Version.compare(mine.parts, latest.parts) < 0 ? .outdated : .current
}

/// Guards against comparing different numbering schemes (e.g. "5.2" with "2026.1" or a build number).
private func sameScale(_ a: [Int], _ b: [Int]) -> Bool {
    guard let x = a.first, let y = b.first else { return false }
    if (a.count == 1) != (b.count == 1), max(x, y) >= 1000 { return false }
    return (x >= 1000) == (y >= 1000) || (a.count == 1 && b.count == 1)
}
