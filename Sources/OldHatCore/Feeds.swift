import Foundation

public struct Release: Codable, Equatable {
    public var version: String
    public var build: String?
    public var published: Date?
    public var download: String?
    /// Fixes a flaw known to be in use by attackers. Only macOS's source says so.
    public var exploited: Bool?
    public init(version: String, build: String? = nil, published: Date? = nil, download: String? = nil, exploited: Bool? = nil) {
        self.version = version; self.build = build; self.published = published; self.download = download; self.exploited = exploited
    }
}

public enum Feeds {
    /// Capture group 1 of every match, highest version first.
    public static func scan(_ text: String, regex: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: regex) else { return nil }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m -> (String, Version)? in
            let r = m.range(at: m.numberOfRanges > 1 ? 1 : 0)
            guard r.location != NSNotFound else { return nil }
            let s = ns.substring(with: r).replacingOccurrences(of: ",", with: ".")
            return Version(s).map { (s, $0) }
        }.max { Version.compare($0.1.parts, $1.1.parts) < 0 }?.0
    }

    public static func json(_ data: Data, path: [PathStep]) -> String? {
        guard var node = try? JSONSerialization.jsonObject(with: data) else { return nil }
        for step in path {
            switch step {
            case .key(let k): guard let n = (node as? [String: Any])?[k] else { return nil }; node = n
            case .index(let i): guard let a = node as? [Any], a.indices.contains(i) else { return nil }; node = a[i]
            }
        }
        return node as? String
    }

    public static func electron(_ yaml: String) -> Release? {
        func value(_ key: String) -> String? {
            yaml.range(of: "(?m)^\(key):.*$", options: .regularExpression).map {
                String(yaml[$0].dropFirst(key.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: " '\"\r"))
            }
        }
        let files = yaml.components(separatedBy: .newlines).compactMap { line -> String? in
            guard let r = line.range(of: #"^\s*(- )?url:\s*"#, options: .regularExpression) else { return nil }
            return line[r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " '\"\r"))
        }
        let file = pick(files + [value("path")].compactMap { $0 }, version: nil)
        return value("version").map { Release(version: $0, published: value("releaseDate").flatMap(parseDate), download: file) }
    }

    /// The archive for this Mac's processor. With `version`, only links that name it (or a lone link) count.
    public static func pick(_ links: [String], version: String?, arm: Bool = isARM) -> String? {
        let other = arm ? #"(x64|x86_64|intel|amd64)"# : #"(arm64|aarch64|apple[-_]?silicon)"#
        let mine = arm ? #"(arm64|aarch64|universal)"# : #"(x64|x86_64|intel|amd64|universal)"#
        func has(_ s: String, _ r: String) -> Bool { s.range(of: r, options: [.regularExpression, .caseInsensitive]) != nil }
        var c = links.filter { has($0, #"\.(zip|dmg|pkg)(\?|$)"#) && !has($0, other) && !has($0, #"(win32|windows|linux|\.exe)"#) }
        if let version, Set(c).count > 1 { c = c.filter { $0.contains(version) } }
        // Prefer an archive we can swap in over an installer package.
        let archives = c.filter { !has($0, #"\.pkg(\?|$)"#) }
        if !archives.isEmpty { c = archives }
        return c.first { has($0, mine) } ?? c.first
    }

    /// Mac archives linked from a JSON or HTML reply.
    public static func links(in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"https://[^\s"'<>\\]+\.(?:zip|dmg|pkg)"#) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    #if arch(arm64)
    public static let isARM = true
    #else
    public static let isARM = false
    #endif

    /// macOS updates within one major version, from the SOFA feed. Moving to a new major version is the user's call.
    public static func sofa(_ data: Data, major: Int) throws -> [Release] {
        struct Feed: Decodable {
            struct OS: Decodable { let SecurityReleases: [Item] }
            struct Item: Decodable { let ProductVersion: String, ReleaseDate: String?, ReleaseType: String?, ActivelyExploitedCVEs: [String]? }
            let OSVersions: [OS]
        }
        return try JSONDecoder().decode(Feed.self, from: data).OSVersions.flatMap(\.SecurityReleases)
            .filter { $0.ReleaseType ?? "OS" == "OS" && $0.ProductVersion.range(of: #"^\d+(\.\d+)*$"#, options: .regularExpression) != nil
                && Version($0.ProductVersion)?.parts.first == major }
            .map { Release(version: $0.ProductVersion, published: $0.ReleaseDate.flatMap(parseDate), exploited: $0.ActivelyExploitedCVEs?.isEmpty == false ? true : nil) }
    }

    /// Stable Sparkle items that can run on `os`.
    public static func sparkle(_ data: Data, os: [Int]) -> [Release] {
        let d = AppcastDelegate(os: os)
        let p = XMLParser(data: data)
        p.delegate = d
        p.parse()
        return d.releases
    }

    public static func parseDate(_ s: String) -> Date? {
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: s) { return d }
        iso.formatOptions.insert(.withFractionalSeconds)
        if let d = iso.date(from: s) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        for fmt in ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm:ss zzz", "dd MMM yyyy HH:mm:ss Z", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
            f.dateFormat = fmt
            if let d = f.date(from: s) { return d }
        }
        return nil
    }
}

public enum PathStep: Codable, Equatable {
    case key(String), index(Int)
    public init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if let i = try? c.decode(Int.self) { self = .index(i) } else { self = .key(try c.decode(String.self)) }
    }
    public func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        switch self { case .key(let k): try c.encode(k); case .index(let i): try c.encode(i) }
    }
}

private final class AppcastDelegate: NSObject, XMLParserDelegate {
    let os: [Int]
    var releases: [Release] = []
    private var item: [String: String]?
    private var text = ""
    private var depth = 0 // >0 inside <sparkle:deltas>, whose enclosures aren't releases
    init(os: [Int]) { self.os = os }

    func parser(_: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        text = ""
        if e == "item" { item = [:] }
        if e == "sparkle:deltas" { depth += 1 }
        if e == "enclosure", depth == 0 {
            if a["sparkle:installationType"] != "package" { item?["download"] = a["url"] }
            for k in ["sparkle:version", "sparkle:shortVersionString"] where item?[k] == nil { item?[k] = a[k] }
        }
    }
    func parser(_: XMLParser, foundCharacters s: String) { text += s }
    func parser(_: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        if e == "sparkle:deltas" { depth -= 1; return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["sparkle:version", "sparkle:shortVersionString", "sparkle:channel", "sparkle:minimumSystemVersion", "sparkle:maximumSystemVersion", "sparkle:os", "pubDate"].contains(e), !t.isEmpty { item?[e] = t }
        text = ""
        guard e == "item", let i = item else { return }
        item = nil
        guard let build = i["sparkle:version"], Version(build) != nil,
              ["", "stable", "release", "production"].contains((i["sparkle:channel"] ?? "").lowercased()),
              i["sparkle:os"].map({ $0 == "macos" }) ?? true else { return }
        if let m = i["sparkle:minimumSystemVersion"].flatMap(Version.init), Version.compare(m.parts, os) > 0 { return }
        if let m = i["sparkle:maximumSystemVersion"].flatMap(Version.init), Version.compare(m.parts, os) < 0 { return }
        let short = i["sparkle:shortVersionString"] ?? build
        // Early builds sometimes put a commit hash here; the build number is the usable one.
        let ok = short.range(of: #"^v?\d+([.\s(]|$)"#, options: .regularExpression) != nil
        releases.append(Release(version: ok ? short : build, build: build, published: i["pubDate"].flatMap(Feeds.parseDate), download: i["download"]))
    }
}
