import AppKit
import OldHatCore
#if canImport(Squirrel)
import ReactiveObjC
import Squirrel
#endif

/// Keeps Old Hat itself up to date. This picks the release; Squirrel.Mac downloads it, checks it's signed by the same
/// developer, and swaps it in after Old Hat has quit, so the app is never replaced while it's running.
@MainActor
final class SelfUpdater: ObservableObject {
    enum State: Equatable { case idle, checking, downloading, ready, failed(String) }

    @Published private(set) var available: SelfUpdate?
    @Published private(set) var state = State.idle
    @Published private(set) var lastChecked: Date?
    /// Set just before quitting to update, so nothing new starts that quitting would cut short.
    private(set) var restarting = false
    private unowned let model: AppModel
    private var timer: Timer?

    /// Only released builds know where to look, so a development build never replaces itself.
    let source: SelfUpdate.Source?
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

    init(model: AppModel) {
        self.model = model
        #if canImport(Squirrel)
        source = SelfUpdate.Source(info: Bundle.main.infoDictionary ?? [:])
        #else
        source = nil
        #endif
    }

    func start() {
        guard source != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in Task { @MainActor in await self?.tick() } }
        Task { await check() }
    }

    private func tick() async {
        if state != .ready, -(lastChecked ?? .distantPast).timeIntervalSinceNow > 4 * 3600 { await check() } else { await updateQuietly() }
    }

    func check() async {
        guard let source, let mine = ReleaseNumber(version), ![.checking, .downloading, .ready].contains(state) else { return }
        state = .checking
        do {
            var r = URLRequest(url: source.releases, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            r.setValue("OldHat/\(version)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: r)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw Installer.Failure.message("GitHub answered \(code).") }
            available = try SelfUpdate.newest(in: data, downloads: source.downloads, after: mine, betas: model.settings.betaUpdates)
            lastChecked = Date()
            state = .idle
        } catch { state = .failed(error.localizedDescription) }
        await updateQuietly()
    }

    private func updateQuietly() async {
        guard model.settings.automaticUpdates, available != nil else { return }
        await download()
        if state == .ready, isIdle { relaunch() }
    }

    /// Nothing on screen and no app being updated, so a restart won't interrupt anything.
    private var isIdle: Bool { model.phases.isEmpty && !NSApp.windows.contains { $0.isVisible && $0.canBecomeKey } }

    /// The button in Settings.
    func install() async {
        await download()
        guard state == .ready else { return }
        guard model.phases.isEmpty else { return } // it stays ready, and installs once that's finished
        relaunch()
    }

    #if canImport(Squirrel)
    private lazy var squirrel = source.flatMap { SQRLUpdater(update: URLRequest(url: $0.releases)) }

    private func download() async {
        guard let update = available, let squirrel, ![.checking, .downloading, .ready].contains(state) else { return }
        state = .downloading
        squirrel.updateRequest = URLRequest(url: update.feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        do {
            guard let staged = try await Self.stage(with: squirrel) else { throw Installer.Failure.message("The update couldn't be prepared.") }
            // Squirrel checks who signed it, not which version it is. Without its staged copy, it cancels the install.
            let got = NSDictionary(contentsOf: staged.appending(path: "Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
            guard got == update.version.description else {
                try? FileManager.default.removeItem(at: staged)
                throw Installer.Failure.message("The download is version \(got ?? "unknown"), not \(update.version).")
            }
            state = .ready
        } catch { state = .failed(error.localizedDescription) }
    }

    /// Downloads and checks the update, and returns where Squirrel put it.
    private static func stage(with squirrel: SQRLUpdater) async throws -> URL? {
        try await withCheckedThrowingContinuation { done in
            var staged: URL?
            _ = squirrel.checkForUpdatesCommand.execute(nil).subscribeNext({ staged = ($0 as? SQRLDownloadedUpdate)?.bundle.bundleURL },
                error: { done.resume(throwing: $0 ?? Installer.Failure.message("The update couldn't be downloaded.")) },
                completed: { done.resume(returning: staged) })
        }
    }

    private func relaunch() {
        guard let squirrel, !restarting else { return }
        restarting = true
        _ = squirrel.relaunchToInstallUpdate().subscribeError { [weak self] error in
            let why = error?.localizedDescription ?? "Old Hat couldn't restart. Quit it to finish updating."
            Task { @MainActor in self?.restarting = false; self?.state = .failed(why) }
        }
    }
    #else
    private func download() async {}
    private func relaunch() {}
    #endif
}
