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
    /// What Squirrel.Mac reads to download this release. Every release carries one.
    public static let feedName = "update.json"
    public let version: ReleaseNumber, feed: URL

    /// Where releases are listed, and where their files must come from.
    public struct Source {
        public let releases: URL, downloads: String

        public init?(info: [String: Any]) {
            if let list = (info["OldHatReleases"] as? String).flatMap(URL.init(string:)), let files = info["OldHatDownloads"] as? String {
                (releases, downloads) = (list, files) // a test build, see tools/test-update.sh
            } else if let repository = info["OldHatRepository"] as? String,
                      let list = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=30") {
                (releases, downloads) = (list, "https://github.com/\(repository)/releases/download/")
            } else { return nil }
        }
    }

    private struct Listed: Decodable {
        struct Asset: Decodable { let name: String, browser_download_url: String }
        let tag_name: String, draft: Bool, prerelease: Bool, assets: [Asset]
    }

    /// The newest release after `current` in GitHub's list. Chosen here because Squirrel compares versions as text, and
    /// so takes 1.0.0-beta.1 to be newer than 1.0.0.
    public static func newest(in data: Data, downloads: String, after current: ReleaseNumber, betas: Bool) throws -> SelfUpdate? {
        try JSONDecoder().decode([Listed].self, from: data).compactMap { r -> SelfUpdate? in
            guard !r.draft, let v = ReleaseNumber(r.tag_name), v > current, betas || !(r.prerelease || v.isBeta),
                  let link = r.assets.first(where: { $0.name == feedName })?.browser_download_url,
                  link.hasPrefix(downloads), let url = URL(string: link) else { return nil }
            return SelfUpdate(version: v, feed: url)
        }.max { $0.version < $1.version }
    }
}
