import AppKit
import OldHatCore
import ServiceManagement
import UserNotifications

struct Settings: Codable, Equatable {
    var policy = Policy()
    var overrides: [String: Override] = [:]
    var checkHours = 4
    var useRegistry = true
    var paused = false
    var automaticUpdates = true // Old Hat's own
    var betaUpdates = false
    var blockBeforeOpening = false
}

extension Settings {
    /// Settings saved by an older version may lack newer options; those keep their defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        func read<T: Decodable>(_ key: CodingKeys, _ path: WritableKeyPath<Settings, T>) throws { if let v = try c.decodeIfPresent(T.self, forKey: key) { self[keyPath: path] = v } }
        try read(.policy, \.policy); try read(.overrides, \.overrides); try read(.checkHours, \.checkHours); try read(.useRegistry, \.useRegistry)
        try read(.paused, \.paused); try read(.automaticUpdates, \.automaticUpdates); try read(.betaUpdates, \.betaUpdates)
        try read(.blockBeforeOpening, \.blockBeforeOpening)
    }
}

struct Pass: Codable, Equatable { var until: Date; var usedToday: Int; var day: String }

private struct Saved: Codable {
    var settings = Settings()
    var records: [String: Record] = [:]
    var passes: [String: Pass] = [:]
    var notified: [String: String] = [:]
}

@MainActor
final class AppModel: ObservableObject {
    static let passMinutes = 15, passesPerDay = 3

    @Published private(set) var apps: [InstalledApp] = []
    @Published private(set) var records: [String: Record] = [:]
    @Published private(set) var passes: [String: Pass] = [:]
    @Published private(set) var checking = false
    @Published var pane: Pane? = .policy
    @Published private(set) var phases: [String: Installer.Phase] = [:]
    @Published private(set) var failures: [String: Error] = [:]
    var onInstalled: ((String) -> Void)?
    var onInstallerOpened: ((String) -> Void)?
    @Published var settings = Settings() {
        didSet {
            guard loaded, settings != oldValue else { return }
            save()
            if settings.useRegistry != oldValue.useRegistry { Task { await checkAll() } }
            if settings.blockBeforeOpening != oldValue.blockBeforeOpening { settings.blockBeforeOpening ? blocker.turnOn() : blocker.turnOff() }
        }
    }

    private(set) lazy var updater = SelfUpdater(model: self)
    private(set) lazy var blocker = LaunchBlocker(model: self)
    private(set) var checker = UpdateChecker(catalog: UpdateChecker.loadCatalog())
    private var notified: [String: String] = [:]
    private var loaded = false
    private let file: URL
    private var timer: Timer?

    init() {
        let home = ProcessInfo.processInfo.environment["OLDHAT_HOME"].map { URL(filePath: $0) }
            ?? URL.applicationSupportDirectory.appending(path: "Old Hat")
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        file = home.appending(path: "state.json")
        if let d = try? Data(contentsOf: file) {
            do {
                let s = try Self.decoder.decode(Saved.self, from: d)
                settings = s.settings; records = s.records; passes = s.passes; notified = s.notified
            } catch {
                // Keep the unreadable file for inspection rather than silently overwriting it.
                try? FileManager.default.moveItem(at: file, to: home.appending(path: "state-unreadable-\(Int(Date().timeIntervalSince1970)).json"))
            }
        }
        loaded = true
        rescan()
    }

    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
    private func save() {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(Saved(settings: settings, records: records, passes: passes, notified: notified)).write(to: file, options: .atomic)
    }

    func start() {
        updater.start()
        blocker.start()
        Task { await checkAll() }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
    }

    private func tick() async {
        rescan()
        let last = records.values.compactMap(\.lastChecked).max() ?? .distantPast
        let fresh = apps.contains { records[$0.id]?.lastChecked == nil }
        if fresh || Date().timeIntervalSince(last) > Double(settings.checkHours) * 3600 { await checkAll() }
        notifyDeadlines()
    }

    // MARK: Queries

    func mode(_ id: String) -> Mode {
        if id == InstalledApp.systemID { return settings.overrides[id]?.mode == .ignore ? .ignore : .warn }
        if let m = settings.overrides[id]?.mode { return m }
        let d = settings.policy.mode
        return d == .block && records[id]?.trusted == false ? .warn : d
    }
    func graceDays(_ id: String) -> Int { settings.overrides[id]?.graceDays ?? settings.policy.graceDays }
    func status(_ app: InstalledApp) -> Status {
        OldHatCore.status(records[app.id], installed: app.version, graceDays: graceDays(app.id), now: Date())
    }
    var outdated: [InstalledApp] {
        apps.filter { mode($0.id) != .ignore && status($0).latest != nil }
            .sorted { (status($0).deadline ?? .distantFuture) < (status($1).deadline ?? .distantFuture) }
    }
    var blockedCount: Int { outdated.filter { isBlocked($0) }.count }
    /// The app a launched bundle belongs to. A launcher's hidden copy counts as the launcher, whose
    /// version we know how to judge; anything else is judged by its own bundle.
    func appLaunched(at url: URL, id: String?) -> InstalledApp? {
        if InstalledApp.isManagedCopy(url), let main = apps.first(where: { $0.id == id }) { return InstalledApp.read(main.url) }
        return InstalledApp.read(url)
    }
    func isBlocked(_ app: InstalledApp) -> Bool {
        !settings.paused && shouldBlock(status(app), mode: mode(app.id), passUntil: passes[app.id]?.until, now: Date())
    }

    struct Blockable: Sendable { var app: InstalledApp, deadline: Date, passUntil: Date? }
    /// Every app with a deadline, passed or not: the extension applies each one on time by itself.
    func blockable() -> [Blockable] {
        guard !settings.paused else { return [] }
        return apps.compactMap { a in
            guard !a.isSystem, mode(a.id) == .block, let deadline = status(a).deadline else { return nil }
            return Blockable(app: a, deadline: deadline, passUntil: passes[a.id]?.until)
        }
    }
    /// Opens an app once the extension knows it's allowed to.
    func open(_ app: InstalledApp) {
        Task { await blocker.sync(); _ = try? await NSWorkspace.shared.openApplication(at: app.url, configuration: .init()) }
    }

    // MARK: Checking

    func rescan() {
        let env = ProcessInfo.processInfo.environment
        let system = env["OLDHAT_SCAN"] == nil || env["OLDHAT_OS_VERSION"] != nil ? [InstalledApp.macOS] : []
        let found = system + InstalledApp.scan()
        if found != apps { apps = found }
        var changed = false
        for a in found {
            if records[a.id] == nil { records[a.id] = Record(firstSeen: Date()); changed = true }
            let before = records[a.id]
            records[a.id]?.prune(a.version)
            changed = changed || before != records[a.id]
        }
        if changed { save() }
    }

    func checkAll() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        rescan()
        await check(apps.filter { mode($0.id) != .ignore })
        notifyDeadlines()
    }

    func check(_ targets: [InstalledApp]) async {
        checker.useRegistry = settings.useRegistry
        let c = checker, feeds = settings.overrides.mapValues(\.feedURL)
        await withTaskGroup(of: (InstalledApp, Result<CheckResult?, Error>).self) { g in
            var queue = targets[...]
            func next() {
                guard let a = queue.popFirst() else { return }
                g.addTask {
                    do { return (a, .success(try await c.check(a, customFeed: feeds[a.id] ?? nil))) }
                    catch { return (a, .failure(error)) }
                }
            }
            for _ in 0..<8 { next() }
            for await (app, result) in g { apply(app, result); next() }
        }
        save()
    }

    private func apply(_ app: InstalledApp, _ result: Result<CheckResult?, Error>) {
        var r = records[app.id] ?? Record(firstSeen: Date())
        switch result {
        case .success(let c?):
            if r.source != nil, r.source != c.source { r.seen = [] } // different source, different numbering
            r.source = c.source; r.updateURL = c.updateURL; r.downloadURL = c.download; r.trusted = c.trusted; r.error = nil; r.lastChecked = Date()
            r.learn(c.releases, installed: app.version, now: Date())
        case .success(nil):
            r.source = nil; r.error = nil; r.seen = []; r.lastChecked = Date()
        case .failure(let e):
            // Keep what we knew: being offline must neither lift nor create a block.
            r.error = e.localizedDescription
        }
        records[app.id] = r
    }

    // MARK: Update passes

    private var today: String { Date().formatted(.iso8601.year().month().day()) }
    func passesLeft(_ id: String) -> Int {
        guard let p = passes[id], p.day == today else { return Self.passesPerDay }
        return max(0, Self.passesPerDay - p.usedToday)
    }
    func grantPass(_ id: String) {
        let used = Self.passesPerDay - passesLeft(id)
        passes[id] = Pass(until: Date().addingTimeInterval(Double(Self.passMinutes) * 60), usedToday: used + 1, day: today)
        save()
    }

    // MARK: Notifications

    private func notifyDeadlines() {
        guard Bundle.main.bundleIdentifier != nil, !settings.paused else { return }
        for a in outdated {
            let s = status(a)
            guard let v = s.latest, let deadline = s.deadline, deadline.timeIntervalSinceNow < 86400, notified[a.id] != today else { continue }
            if case .overdue = s, !a.isSystem { continue } // blocked apps speak for themselves
            notified[a.id] = today
            let c = UNMutableNotificationContent()
            c.title = s.deadline! <= Date() ? "\(a.name) is overdue for an update" : "Update \(a.name) soon"
            c.body = a.isSystem ? "Version \(v) is out." + (isExploited(a.id) ? " It fixes a flaw attackers are already using." : "") + " Install it in Software Update."
                : mode(a.id) == .block
                ? "Version \(v) is out. \(a.name) won't open after \(deadline.formatted(date: .abbreviated, time: .shortened)) until it's updated."
                : "Version \(v) is out."
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: a.id, content: c, trigger: nil))
        }
        save()
    }

    // MARK: Login item

    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do { if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { NSAlert(error: error).runModal() }
        }
    }

    // MARK: Updating

    /// Whether an update you're missing fixes a flaw that's being exploited.
    func isExploited(_ id: String) -> Bool { records[id]?.seen.contains { $0.release.exploited == true } ?? false }

    enum Route { case install, package, store, open, page, system }
    /// The best way to update this app, or nil when all we know is that it's old.
    func route(_ app: InstalledApp) -> Route? {
        let r = records[app.id]
        if app.isSystem { return .system }
        if app.isStoreApp { return r?.updateURL == nil ? nil : .store }
        if r?.downloadURL != nil, Installer.canReplace(app) { return .install }
        if r?.downloadURL != nil, !app.isLauncher {
            if case Installer.Failure.noPackage? = failures[app.id] as? Installer.Failure {} else { return .package }
        }
        if app.selfUpdates, !isBlocked(app) || passesLeft(app.id) > 0 { return .open }
        return r?.updateURL == nil ? nil : .page
    }

    func update(_ app: InstalledApp) {
        let how = route(app)
        failures[app.id] = nil
        switch how {
        case .install, .package: install(app)
        case .open:
            if isBlocked(app) { grantPass(app.id) }
            open(app)
        case .store, .page: openUpdatePage(app)
        case .system: NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension")!)
        case nil: break
        }
    }

    private func running(_ app: InstalledApp) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: app.id).filter { $0.bundleURL?.standardizedFileURL == app.url.standardizedFileURL }
    }

    private func install(_ app: InstalledApp) {
        guard phases[app.id] == nil, let url = records[app.id]?.downloadURL.flatMap(URL.init(string:)) else { return }
        let silent = SilentInstall.isAvailable
        let wasRunning = (route(app) == .install || silent) && !running(app).isEmpty
        if wasRunning, !confirmQuit(app) { return }
        phases[app.id] = .downloading(0)
        Task {
            defer { phases[app.id] = nil }
            do {
                let package = try await Installer(app: app, download: url, knownTeams: checker.source(for: app)?.teamIDs ?? []) { p in Task { @MainActor in if self.phases[app.id] != nil { self.phases[app.id] = p } } }
                    .run { try await self.quit(app) }
                let isPackage = package != nil
                if let package {
                    // Packages that need a restart are left to Installer, which handles it properly.
                    if silent, !package.needsRestart { guard try await installSilently(package, for: app) else { return } }
                    else { try await openInstaller(package.url, for: app) }
                }
                rescan()
                if let now = apps.first(where: { $0.id == app.id }), now.version == app.version { return }
                onInstalled?(app.id)
                if wasRunning { await reopen(app, afterPackage: isPackage) }
            } catch { failures[app.id] = error }
        }
    }

    /// Returns false when the user declined.
    private func installSilently(_ package: Installer.Package, for app: InstalledApp) async throws -> Bool {
        phases[app.id] = .quitting
        try await quit(app)
        phases[app.id] = .approving
        switch await SilentInstall.run(package.url, sha256: package.sha256, team: package.team, name: app.name) {
        case .installed:
            try? FileManager.default.removeItem(at: package.url.deletingLastPathComponent())
            return true
        case .notApproved: return false
        case .failed(let why): throw Installer.Failure.message(why)
        }
    }

    /// Hands over to macOS's Installer, where the user approves it, and waits until it's done or closed.
    private func openInstaller(_ package: URL, for app: InstalledApp) async throws {
        guard let tool = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.installer") else { throw Installer.Failure.noPackage }
        let installer = try await NSWorkspace.shared.open([package], withApplicationAt: tool, configuration: .init())
        phases[app.id] = .waiting
        onInstallerOpened?(app.id)
        while !installer.isTerminated, InstalledApp.read(app.url)?.version == app.version { try await Task.sleep(for: .seconds(2)) }
    }

    /// Opens the app again, unless something else does. macOS restarts some apps itself (Santa, for one), and some
    /// packages open their app when they finish; opening those here too would leave two copies running.
    func reopen(_ app: InstalledApp, afterPackage: Bool) async {
        let folders = [URL(filePath: "/Library/LaunchAgents"), .homeDirectory.appending(path: "Library/LaunchAgents"), app.url.appending(path: "Contents/Library/LaunchAgents")]
        let startsItself = Bundle(url: app.url)?.executableURL.map { LaunchAgents.starts(executable: $0, bundle: app.url, in: folders) } ?? false
        // launchd can hold a restart back for 10 seconds.
        for _ in 0..<(startsItself ? 30 : afterPackage ? 6 : 0) {
            if !running(app).isEmpty { return }
            try? await Task.sleep(for: .milliseconds(500))
        }
        await blocker.sync()
        if running(app).isEmpty { _ = try? await NSWorkspace.shared.openApplication(at: app.url, configuration: .init()) }
    }

    private func confirmQuit(_ app: InstalledApp) -> Bool {
        let a = NSAlert()
        a.messageText = "Update \(app.name) now?"
        a.informativeText = "\(app.name) will quit once the update is downloaded, then open again. You'll be able to save your work."
        a.icon = app.icon
        a.addButton(withTitle: "Update")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }

    /// Asks the app to quit and waits. Never forces it, so unsaved work is safe.
    private func quit(_ app: InstalledApp) async throws {
        // Waits for these copies only: macOS may start a new one straight away.
        let copies = running(app)
        copies.forEach { $0.terminate() }
        for _ in 0..<240 {
            if copies.allSatisfy(\.isTerminated) { return }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw Installer.Failure.message("\(app.name) didn't quit, so it wasn't updated.")
    }

    func openUpdatePage(_ app: InstalledApp) {
        if let s = records[app.id]?.updateURL, let u = URL(string: s), ["https", "macappstore"].contains(u.scheme) { NSWorkspace.shared.open(u) }
    }
}
