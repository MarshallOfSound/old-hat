import AppKit
import OldHatCore
import Security

/// Downloads an app's latest version, proves it comes from the same developer, and swaps it in.
struct Installer {
    enum Phase: Equatable { case downloading(Double), verifying, quitting, installing, approving, waiting }
    enum Failure: LocalizedError {
        case message(String), needsPermission, noPackage
        var errorDescription: String? {
            switch self {
            case .message(let m): m
            case .noPackage: "This app has to be updated from its download page."
            case .needsPermission: "macOS needs your permission for Old Hat to update other apps."
            }
        }
    }

    struct Package { let url: URL, sha256: String, team: String, needsRestart: Bool }

    /// Apps we can safely replace by swapping the bundle.
    static func canReplace(_ app: InstalledApp) -> Bool {
        let fm = FileManager.default
        // Old Hat brings its own extension up to date the next time it opens.
        let isSelf = app.id == Bundle.main.bundleIdentifier
        // Their extensions and helpers are managed by the app's own installer.
        let managed = ["Contents/Library/SystemExtensions", "Contents/Library/LaunchDaemons"]
            .contains { fm.fileExists(atPath: app.url.appending(path: $0).path) }
        return !app.isStoreApp && !app.isLauncher && (isSelf || !managed) && fm.isWritableFile(atPath: app.url.deletingLastPathComponent().path)
            && (try? fm.attributesOfItem(atPath: app.url.path)[.ownerAccountID] as? UInt32) == getuid()
    }

    let app: InstalledApp
    let download: URL
    var knownTeams: [String] = [] // from the app list; empty when it doesn't say
    var expected: String? // the exact version we asked for, when that's known
    var report: @Sendable (Phase) -> Void

    /// Returns nil once the app is replaced, or a verified installer package for the user to open.
    /// `quit` is called once the new copy is verified; it returns when the app is closed.
    func run(quit: @Sendable () async throws -> Void) async throws -> Package? {
        let fm = FileManager.default
        // A second opinion on who makes this app, independent of the copy that's installed.
        if !knownTeams.isEmpty, let mine = Self.team(at: app.url), !knownTeams.contains(mine) {
            throw Failure.message("Your copy is signed by a different developer than Old Hat expects, so it wasn't updated. Use the download page.")
        }
        // Staged on the app's own volume so the final swap is atomic.
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app.url, create: true)
        defer { try? fm.removeItem(at: work) }

        report(.downloading(0))
        let archive = try await fetch(into: work)
        report(.verifying)
        let staged = work.appending(path: "new").appending(path: app.url.lastPathComponent)
        try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let package = try await unpack(archive, in: work, to: staged) {
            let kept = try keep(package)
            // Hashed before the checks, so the checks vouch for exactly these bytes.
            let sha = try SilentInstall.hash(kept)
            try await verifyPackage(kept)
            let restart = (try? await output("/usr/sbin/installer", "-query", "RestartAction", "-pkg", kept.path)) ?? ""
            return Package(url: kept, sha256: sha, team: Self.team(at: app.url) ?? "", needsRestart: !restart.localizedCaseInsensitiveContains("none"))
        }
        try await verify(staged)

        report(.quitting)
        try await quit()
        report(.installing)
        // Exchange the two bundles in one step: there is never a moment with no app installed.
        guard renamex_np(staged.path, app.url.path, UInt32(RENAME_SWAP)) == 0 else {
            throw errno == EPERM ? Failure.needsPermission : Failure.message("Couldn't replace \(app.name): \(String(cString: strerror(errno)))")
        }
        // `staged` is now the old version. Keep it recoverable.
        let old = staged.deletingLastPathComponent().appending(path: "\(app.name) \(app.version.display).app")
        try? fm.moveItem(at: staged, to: old)
        let kept = fm.fileExists(atPath: old.path) ? old : staged
        do { try fm.trashItem(at: kept, resultingItemURL: nil) } catch {
            // Never lose it: `work` is deleted on return.
            let dir = URL.applicationSupportDirectory.appending(path: "Old Hat/Previous Versions")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.moveItem(at: kept, to: dir.appending(path: kept.lastPathComponent))
            NSLog("Old Hat: couldn't use the Trash (\(error.localizedDescription)); kept the old version in \(dir.path)")
        }
        NSWorkspace.shared.noteFileSystemChanged(app.url.path)
        return nil
    }

    // MARK: Download

    private func fetch(into dir: URL) async throws -> URL {
        guard download.scheme == "https" else { throw Failure.message("The download isn't secure (https).") }
        let d = Download(to: dir.appending(path: "download")) { p in report(.downloading(p)) }
        return try await d.start(download)
    }

    /// Puts the app at `staged`, or returns an installer package if that's what the vendor ships.
    private func unpack(_ archive: URL, in work: URL, to staged: URL) async throws -> URL? {
        let h = try FileHandle(forReadingFrom: archive)
        let head = try h.read(upToCount: 4) ?? Data()
        let size = try h.seekToEnd()
        try h.seek(toOffset: size > 512 ? size - 512 : 0)
        let tail = try h.read(upToCount: 4) ?? Data()
        try h.close()

        let root = work.appending(path: "contents")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if head.starts(with: Data("PK".utf8)) {
            try await tool("/usr/bin/ditto", "-xk", archive.path, root.path)
            return try await take(from: root, in: work, to: staged)
        } else if tail == Data("koly".utf8) {
            // Mounted in the usual place: macOS won't read images mounted inside the staging folder.
            let volume = URL(filePath: "/Volumes/OldHat-\(UUID().uuidString)")
            try await tool("/usr/bin/hdiutil", "attach", archive.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", volume.path)
            let taken: Result<URL?, Error>
            do { taken = .success(try await take(from: volume, in: work, to: staged)) } catch { taken = .failure(error) }
            _ = try? await tool("/usr/bin/hdiutil", "detach", volume.path, "-force")
            return try taken.get()
        } else if head == Data("xar!".utf8) {
            let package = work.appending(path: "\(app.name).pkg")
            try FileManager.default.moveItem(at: archive, to: package)
            return package
        } else {
            throw Failure.message("The download is in a format Old Hat can't open.")
        }
    }

    private func take(from root: URL, in work: URL, to staged: URL) async throws -> URL? {
        let replaceable = Self.canReplace(app)
        if replaceable, let found = try? findApp(in: root) {
            try await tool("/usr/bin/ditto", found.path, staged.path)
            return nil
        }
        let packages = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "pkg" }
        // More than one is ambiguous (say, an uninstaller), so leave that to the user.
        guard packages.count == 1 else { throw replaceable ? Failure.message("The download doesn't contain \(app.name).") : Failure.noPackage }
        let copy = work.appending(path: packages[0].lastPathComponent)
        try await tool("/usr/bin/ditto", packages[0].path, copy.path)
        return copy
    }

    /// Moves a verified package somewhere that outlives this run, for Installer to read.
    private func keep(_ package: URL) throws -> URL {
        let fm = FileManager.default
        let dir = URL.cachesDirectory.appending(path: "app.oldhat.mac/Installers")
        try? fm.removeItem(at: dir.appending(path: app.id))
        let mine = dir.appending(path: app.id)
        try fm.createDirectory(at: mine, withIntermediateDirectories: true)
        let kept = mine.appending(path: package.lastPathComponent)
        try fm.moveItem(at: package, to: kept)
        return kept
    }

    private func findApp(in root: URL) throws -> URL {
        _ = try FileManager.default.contentsOfDirectory(atPath: root.path) // surface permission errors instead of "not found"
        var level = [root]
        for _ in 0..<3 {
            let items = level.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? [] }
                .filter { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true }
            if let hit = items.first(where: { $0.pathExtension == "app" && Self.info($0)?["CFBundleIdentifier"] as? String == app.bundleID }) { return hit }
            level = items.filter { $0.hasDirectoryPath && $0.pathExtension.isEmpty }
        }
        throw Failure.message("The download doesn't contain \(app.name).")
    }

    // MARK: Verification

    private static func info(_ url: URL) -> NSDictionary? { NSDictionary(contentsOf: url.appending(path: "Contents/Info.plist")) }

    private func verify(_ new: URL) async throws {
        guard let i = Self.info(new) else { throw Failure.message("The download is damaged.") }
        let v = InstalledVersion(short: i["CFBundleShortVersionString"] as? String ?? "", build: i["CFBundleVersion"] as? String ?? "")
        if let expected {
            guard v.short == expected else { throw Failure.message("The download is version \(v.display), not \(expected).") }
        } else if compare(app.version, to: v.display, build: v.build) != .outdated { throw Failure.message("The download is version \(v.display), which isn't newer than yours.") }
        if let need = (i["LSMinimumSystemVersion"] as? String).flatMap(Version.init) {
            let o = ProcessInfo.processInfo.operatingSystemVersion
            guard Version.compare(need.parts, [o.majorVersion, o.minorVersion, o.patchVersion]) <= 0 else {
                throw Failure.message("The new version needs a later macOS.")
            }
        }
        try Self.checkSignature(of: new, matches: app.url)
        // Gatekeeper's verdict covers notarization and revoked developers.
        do { try await tool("/usr/sbin/spctl", "--assess", "--type", "execute", new.path) }
        catch { throw Failure.message("macOS doesn't trust this download, so it wasn't installed.") }
    }

    /// Packages carry an installer certificate instead of the app's own signature, so match its Team ID.
    func verifyPackage(_ package: URL) async throws {
        guard let mine = Self.team(at: app.url) else { throw Failure.message("Your copy isn't signed by a known developer, so an update can't be verified.") }
        let signature = (try? await output("/usr/sbin/pkgutil", "--check-signature", package.path)) ?? ""
        let leaf = signature.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("1. ") }.map(String.init) ?? ""
        guard leaf.contains("1. Developer ID Installer: "), leaf.trimmingCharacters(in: .whitespaces).hasSuffix("(\(mine))") else {
            throw Failure.message("The installer isn't signed by the same developer, so it wasn't opened.")
        }
        do { try await tool("/usr/sbin/spctl", "--assess", "--type", "install", package.path) }
        catch { throw Failure.message("macOS doesn't trust this installer, so it wasn't opened.") }

        // Refuse one that says it holds a version no newer than the installed app.
        let open = package.deletingLastPathComponent().appending(path: "expanded-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: open) }
        try await tool("/usr/sbin/pkgutil", "--expand", package.path, open.path)
        let files = FileManager.default.enumerator(at: open, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        for f in files where f.lastPathComponent == "PackageInfo" {
            guard let xml = try? XMLDocument(contentsOf: f), let bundles = try? xml.nodes(forXPath: "//bundle[@CFBundleShortVersionString]") else { continue }
            for case let b as XMLElement in bundles where b.attribute(forName: "id")?.stringValue == app.bundleID {
                let v = b.attribute(forName: "CFBundleShortVersionString")?.stringValue ?? ""
                if compare(app.version, to: v, build: b.attribute(forName: "CFBundleVersion")?.stringValue) == .current {
                    throw Failure.message("The installer has version \(v), which isn't newer than yours.")
                }
            }
        }
    }

    static func team(at url: URL) -> String? {
        var c: SecStaticCode?, d: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &c) == errSecSuccess, let c else { return nil }
        SecCodeCopySigningInformation(c, SecCSFlags(rawValue: kSecCSSigningInformation), &d)
        return (d as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// The new bundle must be intact and satisfy the installed app's own designated requirement,
    /// the same identity test macOS uses, plus carry the same developer Team ID.
    static func checkSignature(of new: URL, matches installed: URL) throws {
        func code(_ u: URL) throws -> SecStaticCode {
            var c: SecStaticCode?
            guard SecStaticCodeCreateWithPath(u as CFURL, [], &c) == errSecSuccess, let c else { throw Failure.message("Couldn't read the app's signature.") }
            return c
        }
        func team(_ c: SecStaticCode) -> String? {
            var d: CFDictionary?
            SecCodeCopySigningInformation(c, SecCSFlags(rawValue: kSecCSSigningInformation), &d)
            return (d as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
        }
        let old = try code(installed), fresh = try code(new)
        var req: SecRequirement?
        guard let mine = team(old), SecCodeCopyDesignatedRequirement(old, [], &req) == errSecSuccess, let req else {
            throw Failure.message("Your copy isn't signed by a known developer, so an update can't be verified.")
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(fresh, flags, req) == errSecSuccess, team(fresh) == mine else {
            throw Failure.message("The download isn't signed by the same developer, so it wasn't installed.")
        }
    }

    private func output(_ path: String, _ args: String...) async throws -> String {
        try await Task.detached {
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(filePath: path); p.arguments = args
            p.standardInput = FileHandle.nullDevice; p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw Failure.message("Couldn't check the installer.") }
            return String(decoding: data, as: UTF8.self)
        }.value
    }

    @discardableResult
    private func tool(_ path: String, _ args: String...) async throws -> Int32 {
        let p = Process()
        p.executableURL = URL(filePath: path)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        let status: Int32 = try await withCheckedThrowingContinuation { c in
            p.terminationHandler = { c.resume(returning: $0.terminationStatus) }
            do { try p.run() } catch { p.terminationHandler = nil; c.resume(throwing: error) }
        }
        guard status == 0 else { throw Failure.message("Couldn't unpack the download.") }
        return status
    }
}

private final class Download: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let file: URL
    private let progress: @Sendable (Double) -> Void
    private var done: CheckedContinuation<URL, Error>?
    private var shown = 0.0
    private var failure: Error?

    init(to file: URL, progress: @escaping @Sendable (Double) -> Void) { self.file = file; self.progress = progress }

    func start(_ url: URL) async throws -> URL {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh) OldHat/1.0"]
        let s = URLSession(configuration: c, delegate: self, delegateQueue: nil)
        defer { s.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { done = $0; s.downloadTask(with: url).resume() }
    }
    func urlSession(_: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten n: Int64, totalBytesExpectedToWrite total: Int64) {
        let p = total > 0 ? Double(n) / Double(total) : 0
        if p - shown >= 0.01 { shown = p; progress(p) }
    }
    func urlSession(_: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo tmp: URL) {
        let code = (t.response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { failure = Installer.Failure.message("The download server answered \(code)."); return }
        do { try FileManager.default.moveItem(at: tmp, to: file) } catch { failure = error }
    }
    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
        if let e = e ?? failure { done?.resume(throwing: e) } else { done?.resume(returning: file) }
        done = nil
    }
    func urlSession(_: URLSession, task: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest r: URLRequest) async -> URLRequest? {
        r.url?.scheme == "https" ? r : nil
    }
}
