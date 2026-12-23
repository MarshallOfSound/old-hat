import Foundation
import OldHatCore

struct CheckResult {
    var releases: [Release]
    var source: String
    var updateURL: String?
    var trusted = true
    var download: String?
    var links: [String] = [] // archives mentioned in the reply
}

struct CheckError: LocalizedError { let errorDescription: String?; init(_ s: String) { errorDescription = s } }

/// Asks each app's own update source for its latest version, most authoritative first.
struct UpdateChecker {
    let catalog: Catalog
    var useRegistry = true
    private let http = HTTP()

    static func loadCatalog() -> Catalog {
        let path = ProcessInfo.processInfo.environment["OLDHAT_SOURCES"].map { URL(filePath: $0) }
            ?? Bundle.main.url(forResource: "Sources", withExtension: "json")
        guard let path, let d = try? Data(contentsOf: path) else { return Catalog([]) }
        do { return Catalog(try JSONDecoder().decode([Source].self, from: d)) }
        catch { NSLog("Old Hat: Sources.json is unreadable: \(error)"); return Catalog([]) }
    }

    func source(for app: InstalledApp) -> Source? {
        catalog.match(bundleID: app.bundleID, fileName: app.url.lastPathComponent, major: Version(app.version.short)?.parts.first)
    }

    /// Returns nil when there is nowhere to look; throws when every source failed.
    func check(_ app: InstalledApp, customFeed: String?) async throws -> CheckResult? {
        if app.isSystem {
            let d = try await http.get("https://sofafeed.macadmins.io/v2/macos_data_feed.json").0
            let r = try Feeds.sofa(d, major: Version(app.version.short)?.parts.first ?? 0)
            if r.isEmpty { throw CheckError("SOFA doesn't list this version of macOS") }
            return CheckResult(releases: r, source: "SOFA (Mac Admins)")
        }
        if let c = customFeed, !c.isEmpty { return try await custom(c) }
        let known = source(for: app)
        var attempts: [() async throws -> CheckResult] = []
        if app.isStoreApp {
            attempts.append { try await appStore(app) }
        } else {
            if let f = app.sparkleFeed {
                attempts.append { CheckResult(releases: try await sparkle(f), source: "Sparkle feed (from app)", updateURL: known?.homepage) }
            }
            let yml = app.url.appending(path: "Contents/Resources/app-update.yml")
            if let t = try? String(contentsOf: yml, encoding: .utf8), let u = Self.electronFeed(t) {
                attempts.append { try await electronOrGitHub(u, homepage: known?.homepage) }
            }
            if let s = known, s.registry != true || useRegistry { attempts.append { try await catalogued(s) } }
        }
        var last: Error?
        for a in attempts {
            do {
                var r = try await a()
                if let top = Record.newest(r.releases) {
                    r.download = top.download ?? known?.downloadTemplate(for: top.version) ?? Feeds.pick(r.links, version: top.version)
                    return r
                }
                last = CheckError("The feed lists no usable version")
            } catch { last = error }
        }
        if let last { throw last }
        return nil
    }

    // MARK: Sources

    /// Feeds may give download links relative to themselves.
    private static func absolute(_ r: [Release], base: String) -> [Release] {
        r.map { var x = $0; x.download = x.download.flatMap { URL(string: $0, relativeTo: URL(string: base))?.absoluteString }; return x }
    }

    private func sparkle(_ url: String) async throws -> [Release] {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return Self.absolute(Feeds.sparkle(try await http.get(url).0, os: [v.majorVersion, v.minorVersion, v.patchVersion]), base: url)
    }

    private func appStore(_ app: InstalledApp) async throws -> CheckResult {
        let key = app.storeID.map { "id=\($0)" } ?? "bundleId=\(app.bundleID)"
        let country = (Locale.current.region?.identifier ?? "US").lowercased()
        struct Reply: Decodable {
            struct Item: Decodable { let version: String, trackViewUrl: String, kind: String?, currentVersionReleaseDate: String?, minimumOsVersion: String? }
            let results: [Item]
        }
        for c in country == "us" ? ["us"] : [country, "us"] {
            let (d, _) = try await http.get("https://itunes.apple.com/lookup?\(key)&country=\(c)&entity=desktopSoftware")
            guard let i = try JSONDecoder().decode(Reply.self, from: d).results.first else { continue }
            let mac = i.kind == "mac-software"
            let o = ProcessInfo.processInfo.operatingSystemVersion
            let link = i.trackViewUrl.replacingOccurrences(of: "https://", with: "macappstore://")
            if mac, let need = i.minimumOsVersion.flatMap(Version.init),
               Version.compare(need.parts, [o.majorVersion, o.minorVersion, o.patchVersion]) > 0 {
                throw CheckError("The latest version needs macOS \(i.minimumOsVersion!)")
            }
            // Universal listings report the iPhone version, which can run ahead of the Mac one.
            return CheckResult(releases: [Release(version: i.version, published: i.currentVersionReleaseDate.flatMap(Feeds.parseDate))],
                               source: mac ? "Mac App Store" : "App Store (shared iOS listing)", updateURL: link, trusted: mac)
        }
        throw CheckError("Not found in the App Store")
    }

    static func electronFeed(_ yml: String) -> String? {
        func v(_ k: String) -> String? {
            yml.range(of: "(?m)^\(k):.*$", options: .regularExpression).map {
                String(yml[$0].dropFirst(k.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: " '\"\r"))
            }
        }
        switch v("provider") {
        case "github": if let o = v("owner"), let r = v("repo") { return "https://github.com/\(o)/\(r)" }
        case "generic": if let u = v("url"), u.hasPrefix("https://") {
            return (u.hasSuffix("/") ? u : u + "/") + "\(v("channel") ?? "latest")-mac.yml" }
        case "s3": if let b = v("bucket") {
            let p = v("path").map { $0.hasPrefix("/") ? $0 : "/" + $0 } ?? ""
            return "https://\(b).s3.amazonaws.com\(p)/\(v("channel") ?? "latest")-mac.yml" }
        default: break
        }
        return nil
    }

    private func electronOrGitHub(_ url: String, homepage: String?) async throws -> CheckResult {
        if url.hasPrefix("https://github.com/") { return try await github(url, regex: nil, label: "GitHub releases (from app)") }
        guard let r = Feeds.electron(String(decoding: try await http.get(url).0, as: UTF8.self)) else { throw CheckError("Unreadable update manifest") }
        return CheckResult(releases: Self.absolute([r], base: url), source: "Update manifest (from app)", updateURL: homepage)
    }

    private func github(_ repo: String, regex: String?, label: String) async throws -> CheckResult {
        // The /latest redirect names the newest stable tag without spending API quota.
        let hops = try await http.head(repo + "/releases/latest")
        guard let page = hops.last(where: { $0.contains("/releases/tag/") }),
              let tag = page.components(separatedBy: "/releases/tag/").last?.removingPercentEncoding,
              let v = Feeds.scan(tag, regex: regex ?? #"^v?(\d+(?:\.\d+)+)$"#) else { throw CheckError("No recognisable release tag") }
        return CheckResult(releases: [Release(version: v)], source: label, updateURL: page)
    }

    private func catalogued(_ s: Source) async throws -> CheckResult {
        #if arch(arm64)
        let url = s.url
        #else
        let url = s.urlIntel ?? s.url
        #endif
        let host = URL(string: url)?.host() ?? "vendor"
        var out = CheckResult(releases: [], source: s.registry == true ? "Homebrew registry" : "Vendor: \(host)", updateURL: s.homepage)
        func single(_ v: String?) throws -> [Release] {
            guard let v else { throw CheckError("\(host) changed its format") }
            // "6.0.6,3247" is version,build
            let p = v.split(separator: ",")
            return [Release(version: String(p.first ?? ""), build: p.count > 1 && Int(p[1]) != nil ? String(p[1]) : nil)]
        }
        let body = try s.post.map { try JSONEncoder().encode($0) }
        switch s.kind {
        case .github: return try await github(url, regex: s.regex, label: "GitHub releases")
        case .sparkle: out.releases = try await sparkle(url)
        case .electron: out.releases = Feeds.electron(String(decoding: try await http.get(url).0, as: UTF8.self)).map { Self.absolute([$0], base: url) } ?? []
        case .json:
            let d = try await http.get(url, post: body).0
            out.releases = try single(Feeds.json(d, path: s.path ?? []))
            out.links = Feeds.links(in: String(decoding: d, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/"))
        case .page:
            let t = String(decoding: try await http.get(url, post: body).0, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
            out.releases = try single(s.regex.flatMap { Feeds.scan(t, regex: $0) })
            out.links = Feeds.links(in: t)
        case .header:
            let t = try await http.head(url).joined(separator: "\n")
            out.links = Feeds.links(in: t)
            out.releases = try single(s.regex.flatMap { Feeds.scan(t, regex: $0) })
        }
        return out
    }

    private func withDownload(_ r: CheckResult) -> CheckResult {
        var r = r; r.download = Record.newest(r.releases)?.download; return r
    }

    /// A user-supplied URL: GitHub repo, Sparkle appcast, electron manifest, or JSON with a version field.
    private func custom(_ url: String) async throws -> CheckResult {
        if let r = url.range(of: #"^https://github\.com/[^/]+/[^/]+"#, options: .regularExpression) {
            return try await github(String(url[r]), regex: nil, label: "Custom: GitHub")
        }
        let d = try await http.get(url).0
        let label = "Custom: \(URL(string: url)?.host() ?? "file")"
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let items = Feeds.sparkle(d, os: [v.majorVersion, v.minorVersion, v.patchVersion])
        if !items.isEmpty { return withDownload(CheckResult(releases: Self.absolute(items, base: url), source: label)) }
        for k in ["version", "latestVersion", "tag_name", "name"] {
            if let s = Feeds.json(d, path: [.key(k)]), Version(s) != nil { return CheckResult(releases: [Release(version: s)], source: label) }
        }
        if let r = Feeds.electron(String(decoding: d, as: UTF8.self)) { return withDownload(CheckResult(releases: Self.absolute([r], base: url), source: label)) }
        throw CheckError("Couldn't find a version at that address")
    }
}

/// Minimal HTTPS client. Sends nothing about this Mac beyond the request itself.
final class HTTP: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 40
        c.httpMaximumConnectionsPerHost = 4
        c.httpCookieAcceptPolicy = .never
        c.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh) OldHat/1.0"]
        return URLSession(configuration: c)
    }()

    private func request(_ s: String) throws -> URLRequest {
        guard let u = URL(string: s), u.scheme == "https" || u.isFileURL else { throw CheckError("Not an https address") }
        return URLRequest(url: u)
    }

    func get(_ url: String, post: Data? = nil) async throws -> (Data, URLResponse) {
        var r = try request(url)
        if let post { r.httpMethod = "POST"; r.httpBody = post; r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (d, resp) = try await session.data(for: r)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { throw CheckError("\(r.url?.host() ?? "Server") answered \(h.statusCode)") }
        return (d, resp)
    }

    /// Every redirect target, plus the final Content-Disposition.
    func head(_ url: String) async throws -> [String] {
        var r = try request(url)
        r.httpMethod = "HEAD"
        let hops = Hops()
        let (_, resp) = try await session.data(for: r, delegate: hops)
        var out = hops.urls
        if let h = resp as? HTTPURLResponse, let cd = h.value(forHTTPHeaderField: "Content-Disposition") { out.append(cd) }
        if out.isEmpty, let h = resp as? HTTPURLResponse, h.statusCode >= 400 { throw CheckError("\(r.url?.host() ?? "Server") answered \(h.statusCode)") }
        return out
    }

    private final class Hops: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        var urls: [String] = []
        func urlSession(_: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? {
            if let u = newRequest.url?.absoluteString { urls.append(u) }
            return newRequest.url?.scheme == "https" ? newRequest : nil
        }
    }
}

private extension Source {
    func downloadTemplate(for version: String) -> String? {
        (Feeds.isARM ? download : downloadIntel ?? download)?.replacingOccurrences(of: "{version}", with: version)
    }
}
