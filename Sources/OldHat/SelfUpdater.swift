import AppKit
import OldHatCore

/// Keeps Old Hat itself up to date from its GitHub releases, using the same checks as every other app.
@MainActor
final class SelfUpdater: ObservableObject {
    enum State: Equatable { case idle, checking, working(Installer.Phase), failed(String) }

    @Published private(set) var available: SelfUpdate?
    @Published private(set) var state = State.idle
    @Published private(set) var lastChecked: Date?
    private unowned let model: AppModel
    private var timer: Timer?

    /// Only released builds know where to look, so a development build never replaces itself.
    let repository = Bundle.main.object(forInfoDictionaryKey: "OldHatRepository") as? String
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    private var busy: Bool { switch state { case .checking, .working: true; default: false } }

    init(model: AppModel) { self.model = model }

    func start() {
        guard repository != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in Task { @MainActor in await self?.tick() } }
        Task { await check() }
    }

    private func tick() async {
        if -(lastChecked ?? .distantPast).timeIntervalSinceNow > 4 * 3600 { await check() } else { await installQuietly() }
    }

    func check() async {
        guard let repository, let mine = ReleaseNumber(version), !busy else { return }
        state = .checking
        do {
            var r = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=30")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            r.setValue("OldHat/\(version)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: r)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw Installer.Failure.message("GitHub answered \(code).") }
            available = try SelfUpdate.newest(in: data, repository: repository, after: mine, betas: model.settings.betaUpdates)
            lastChecked = Date()
            state = .idle
        } catch { state = .failed(error.localizedDescription) }
        await installQuietly()
    }

    /// Waits for a moment when a restart won't interrupt anything.
    private func installQuietly() async {
        let showing = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
        if model.settings.automaticUpdates, available != nil, !showing, model.phases.isEmpty { await install() }
    }

    func install() async {
        guard let update = available, !busy, let me = InstalledApp.read(Bundle.main.bundleURL, includingSelf: true) else { return }
        guard Installer.canReplace(me) else { return state = .failed("Move Old Hat to your Applications folder so it can update itself.") }
        state = .working(.downloading(0))
        do {
            let installer = Installer(app: me, download: update.download, expected: update.version.description) { p in
                Task { @MainActor in if case .working = self.state { self.state = .working(p) } }
            }
            guard try await installer.run(quit: {}) == nil else { throw Installer.Failure.message("The update isn't in the expected format.") }
            relaunch()
        } catch { state = .failed(error.localizedDescription) }
    }

    /// Opens the new copy once this one has gone; only one may run at a time.
    private func relaunch() {
        let p = Process()
        p.executableURL = URL(filePath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open \"$2\"", "oldhat", String(getpid()), Bundle.main.bundlePath]
        do { try p.run() } catch { return state = .failed("The update is installed. Quit and open Old Hat to use it.") }
        NSApp.terminate(nil)
    }
}
