import AppKit
import OldHatCore

struct InstalledApp: Identifiable, Equatable {
    var id: String { bundleID }
    let bundleID: String
    let name: String
    let url: URL
    let version: InstalledVersion
    let sparkleFeed: String?
    let storeID: Int?      // Mac App Store item, when installed from there
    let isStoreApp: Bool
    let selfUpdates: Bool  // ships an updater we recognise
    let isLauncher: Bool   // really runs from copies it manages in Application Support

    static let systemID = "com.apple.macOS"
    var isSystem: Bool { bundleID == Self.systemID }
    /// macOS itself, listed like an app. It can only be reminded about: there's no launch to stop.
    static var macOS: InstalledApp {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let short = ProcessInfo.processInfo.environment["OLDHAT_OS_VERSION"]
            ?? "\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
        return InstalledApp(bundleID: systemID, name: "macOS", url: URL(filePath: "/System/Applications/System Settings.app"),
                            version: InstalledVersion(short: short, build: ""), sparkleFeed: nil, storeID: nil, isStoreApp: false, selfUpdates: false, isLauncher: false)
    }

    var icon: NSImage { NSWorkspace.shared.icon(forFile: url.path) }

    /// Reads Info.plist from disk every time: Bundle caches it, which would hide an in-place update.
    static func read(_ url: URL, copies known: [String: [String]]? = nil, includingSelf: Bool = false) -> InstalledApp? {
        guard url.pathExtension == "app",
              let info = NSDictionary(contentsOf: url.appending(path: "Contents/Info.plist")),
              let id = info["CFBundleIdentifier"] as? String else { return nil }
        let store = FileManager.default.fileExists(atPath: url.appending(path: "Contents/_MASReceipt/receipt").path)
        // Apple's own non-Store apps (Safari, Terminal...) update with macOS, not on their own.
        if (id == Bundle.main.bundleIdentifier && !includingSelf) || (id.hasPrefix("com.apple.") && !store) { return nil }
        if info["CrAppModeShortcutID"] != nil { return nil } // Chrome web-app shortcut; Chrome itself is what updates
        let feed = (info["SUFeedURL"] as? String)?.trimmingCharacters(in: .whitespaces)
        let copies = isManagedCopy(url) || includingSelf ? [] : (known ?? managedCopies(of: id))[id] ?? []
        return InstalledApp(
            bundleID: id,
            name: FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""),
            url: url,
            version: effectiveVersion(InstalledVersion(short: info["CFBundleShortVersionString"] as? String ?? "",
                                                       build: info["CFBundleVersion"] as? String ?? ""), copies: copies),
            sparkleFeed: feed.flatMap { $0.hasPrefix("https://") ? $0 : nil },
            storeID: store ? MDItemCreateWithURL(nil, url as CFURL).flatMap {
                MDItemCopyAttribute($0, "kMDItemAppStoreAdamID" as CFString) as? Int } : nil,
            isStoreApp: store,
            selfUpdates: !copies.isEmpty || info["KSProductID"] != nil || ["Frameworks/Sparkle.framework", "Frameworks/Squirrel.framework", "Resources/app-update.yml"]
                .contains { FileManager.default.fileExists(atPath: url.appending(path: "Contents/" + $0).path) },
            isLauncher: !copies.isEmpty)
    }

    static func isManagedCopy(_ url: URL) -> Bool { url.path.hasPrefix(URL.applicationSupportDirectory.path + "/") }

    /// Versions of app copies kept in Application Support, by bundle ID. Asks Spotlight's index
    /// rather than opening those folders, which macOS protects as the app's private data.
    private static func managedCopies(of id: String? = nil) -> [String: [String]] {
        if ProcessInfo.processInfo.environment["OLDHAT_DEMO"] == "update" { return [:] }
        let safe = id?.filter { $0.isLetter || $0.isNumber || ".-_".contains($0) }
        let text = safe.map { "kMDItemCFBundleIdentifier == '\($0)'" } ?? "kMDItemContentType == 'com.apple.application-bundle'"
        guard let q = MDQueryCreate(nil, text as CFString, nil, nil) else { return [:] }
        MDQuerySetSearchScope(q, [URL.applicationSupportDirectory.path] as CFArray, 0)
        MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue))
        var out: [String: [String]] = [:]
        for i in 0..<MDQueryGetResultCount(q) {
            guard let raw = MDQueryGetResultAtIndex(q, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            if let v = MDItemCopyAttribute(item, kMDItemVersion) as? String, let i = MDItemCopyAttribute(item, kMDItemCFBundleIdentifier) as? String {
                out[i, default: []].append(v)
            }
        }
        return out
    }

    static func scan() -> [InstalledApp] {
        var roots = [URL(filePath: "/Applications"), URL.homeDirectory.appending(path: "Applications")]
        if let extra = ProcessInfo.processInfo.environment["OLDHAT_SCAN"] { roots = [URL(filePath: extra)] }
        var found: [String: InstalledApp] = [:]
        let copies = managedCopies()
        func walk(_ dir: URL, _ depth: Int) {
            for u in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [] {
                if u.pathExtension == "app" {
                    if let a = read(u, copies: copies), found[a.bundleID] == nil { found[a.bundleID] = a }
                } else if depth < 2, (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    walk(u, depth + 1)
                }
            }
        }
        roots.forEach { walk($0, 0) }
        return found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
