import Foundation

/// A release number like 1.4.0 or 1.4.0-beta.2, ordered the way semver.org defines.
public struct ReleaseNumber: Comparable, CustomStringConvertible {
    public let core: [Int], pre: [String]
    public var isBeta: Bool { !pre.isEmpty }
    public var description: String { core.map(String.init).joined(separator: ".") + (pre.isEmpty ? "" : "-" + pre.joined(separator: ".")) }

    public init?(_ raw: String) {
        guard let m = raw.wholeMatch(of: #/v?(\d{1,6})\.(\d{1,6})\.(\d{1,6})(?:-([0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*))?/#) else { return nil }
        core = [m.1, m.2, m.3].compactMap { Int($0) }
        pre = m.4.map { $0.split(separator: ".").map(String.init) } ?? []
    }

    public static func < (a: Self, b: Self) -> Bool {
        if a.core != b.core { return a.core.lexicographicallyPrecedes(b.core) }
        if a.pre.isEmpty || b.pre.isEmpty { return !a.pre.isEmpty && b.pre.isEmpty }
        for (x, y) in zip(a.pre, b.pre) where x != y {
            switch (Int(x), Int(y)) {
            case let (i?, j?): return i < j
            case (_?, nil): return true
            case (nil, _?): return false
            default: return x < y
            }
        }
        return a.pre.count < b.pre.count
    }
}

public struct SelfUpdate: Equatable {
    public let version: ReleaseNumber, download: URL

    private struct Listed: Decodable {
        struct Asset: Decodable { let name: String, browser_download_url: String }
        let tag_name: String, draft: Bool, prerelease: Bool, assets: [Asset]
    }

    /// The newest release after `current` in GitHub's list for `repository` ("owner/name").
    public static func newest(in data: Data, repository: String, after current: ReleaseNumber, betas: Bool) throws -> SelfUpdate? {
        try JSONDecoder().decode([Listed].self, from: data).compactMap { r -> SelfUpdate? in
            guard !r.draft, let v = ReleaseNumber(r.tag_name), v > current, betas || !(r.prerelease || v.isBeta),
                  let link = r.assets.first(where: { $0.name.hasSuffix(".zip") })?.browser_download_url,
                  link.hasPrefix("https://github.com/\(repository)/releases/download/"), let url = URL(string: link) else { return nil }
            return SelfUpdate(version: v, download: url)
        }.max { $0.version < $1.version }
    }
}
