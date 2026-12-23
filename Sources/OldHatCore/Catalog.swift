import Foundation

/// One entry of Sources.json: where a vendor publishes its current version.
public struct Source: Codable {
    public enum Kind: String, Codable { case sparkle, json, electron, page, header, github }
    public var id: String, name: String
    public var apps: [String], bundleIDs: [String]
    public var hintIDs: [String]?
    public var homepage: String?
    public var kind: Kind
    public var url: String
    public var urlIntel: String?
    public var regex: String?
    /// Vendor download address; `{version}` stands for the version being installed.
    public var download: String?, downloadIntel: String?
    /// Developer signatures this app is known to carry.
    public var teamIDs: [String]?
    public var path: [PathStep]?
    public var post: [String: PostValue]?
    /// True when this is a third-party registry's record rather than the vendor's own endpoint.
    public var registry: Bool?

    public init(id: String, name: String, apps: [String], bundleIDs: [String], kind: Kind, url: String) {
        self.id = id; self.name = name; self.apps = apps; self.bundleIDs = bundleIDs; self.kind = kind; self.url = url
    }
}

public enum PostValue: Codable {
    case int(Int), string(String)
    public init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if let i = try? c.decode(Int.self) { self = .int(i) } else { self = .string(try c.decode(String.self)) }
    }
    public func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        switch self { case .int(let i): try c.encode(i); case .string(let s): try c.encode(s) }
    }
}

public struct Catalog {
    private var byID: [String: [Source]] = [:]
    private var byApp: [String: [Source]] = [:]
    public let count: Int

    public init(_ sources: [Source]) {
        count = sources.count
        for s in sources {
            for i in s.bundleIDs { byID[i.lowercased(), default: []].append(s) }
            for a in s.apps { byApp[a.lowercased(), default: []].append(s) }
        }
    }

    /// Matches by bundle ID, else by file name when nothing contradicts it. Ambiguity returns nil.
    public func match(bundleID: String, fileName: String, major: Int?) -> Source? {
        let id = bundleID.lowercased()
        var hits = byID[id] ?? []
        if hits.isEmpty {
            hits = (byApp[fileName.lowercased()] ?? []).filter { s in
                let known = (s.bundleIDs + (s.hintIDs ?? [])).map { $0.lowercased() }
                return known.isEmpty || known.contains(id)
            }
        }
        // Someone on Foo 6 is held to Foo 6 ("foo@6"), not to a paid upgrade.
        if let major, let pinned = hits.first(where: { $0.id.hasSuffix("@\(major)") }) { return pinned }
        let base = hits.filter { !$0.id.contains("@") }
        return base.count == 1 ? base[0] : nil
    }
}
