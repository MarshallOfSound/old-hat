import Foundation

public enum Mode: String, Codable, CaseIterable { case block, warn, ignore }

public struct Policy: Codable, Equatable {
    public var mode: Mode = .block
    public var graceDays = 3
    public init(mode: Mode = .block, graceDays: Int = 3) { self.mode = mode; self.graceDays = graceDays }
}

/// Per-app exceptions; nil means "use the default".
public struct Override: Codable, Equatable {
    public var mode: Mode?
    public var graceDays: Int?
    public var feedURL: String?
    public init(mode: Mode? = nil, graceDays: Int? = nil, feedURL: String? = nil) {
        self.mode = mode; self.graceDays = graceDays; self.feedURL = feedURL
    }
    public var isEmpty: Bool { mode == nil && graceDays == nil && (feedURL ?? "").isEmpty }
}

/// What we've learned about one app over time.
public struct Record: Codable, Equatable {
    public struct Seen: Codable, Equatable {
        public var release: Release
        public var since: Date
    }
    public var firstSeen: Date
    public var seen: [Seen] = []
    public var lastChecked: Date?
    public var source: String?
    public var error: String?
    public var updateURL: String?
    /// Direct download of the newest version, when one is known.
    public var downloadURL: String?
    /// False when the source can't be trusted enough to block by default (e.g. iOS-shared App Store listings).
    public var trusted = true
    public init(firstSeen: Date) { self.firstSeen = firstSeen }

    /// Adds releases newer than `installed`. The clock starts when a release came out, but never
    /// before Old Hat began watching the app, so installing Old Hat can't lock anything instantly.
    public mutating func learn(_ releases: [Release], installed: InstalledVersion, now: Date) {
        for r in releases where compare(installed, to: r.version, build: r.build) == .outdated {
            if seen.contains(where: { $0.release.version == r.version && $0.release.build == r.build }) { continue }
            seen.append(Seen(release: r, since: min(now, max(firstSeen, r.published ?? now))))
        }
        // Forget pulled releases: nothing above the vendor's current newest may be required.
        if let top = Record.newest(releases) {
            seen.removeAll { s in
                guard let a = Version(s.release.version), let b = Version(top.version) else { return false }
                return Version.compare(a.parts, b.parts) > 0
            }
        }
        prune(installed)
    }

    public mutating func prune(_ installed: InstalledVersion) {
        seen.removeAll { compare(installed, to: $0.release.version, build: $0.release.build) != .outdated }
    }

    public static func newest(_ r: [Release]) -> Release? {
        r.max { a, b in
            if let x = a.build.flatMap(Version.init), let y = b.build.flatMap(Version.init) {
                return Version.compare(x.parts, y.parts) < 0
            }
            return Version.compare(Version(a.version)?.parts ?? [], Version(b.version)?.parts ?? []) < 0
        }
    }
}

public enum Status: Equatable {
    case unknown                                   // no source, or never checked
    case current
    case due(latest: String, deadline: Date)       // outdated, within the grace period
    case overdue(latest: String, deadline: Date)   // outdated, past it

    public var latest: String? {
        switch self { case .due(let v, _), .overdue(let v, _): v; default: nil }
    }
    public var deadline: Date? {
        switch self { case .due(_, let d), .overdue(_, let d): d; default: nil }
    }
}

public func status(_ record: Record?, installed: InstalledVersion, graceDays: Int, now: Date) -> Status {
    guard let record, record.lastChecked != nil, record.source != nil else { return .unknown }
    let newer = record.seen.filter { compare(installed, to: $0.release.version, build: $0.release.build) == .outdated }
    // Measured from the *oldest* missed release, so frequent releases can't keep resetting the clock.
    guard let since = newer.map(\.since).min(), let latest = Record.newest(newer.map(\.release)) else { return .current }
    let deadline = since.addingTimeInterval(Double(graceDays) * 86400)
    return now >= deadline ? .overdue(latest: latest.version, deadline: deadline) : .due(latest: latest.version, deadline: deadline)
}

public func shouldBlock(_ s: Status, mode: Mode, passUntil: Date?, now: Date) -> Bool {
    guard mode == .block, case .overdue = s else { return false }
    return !(passUntil.map { $0 > now } ?? false)
}
