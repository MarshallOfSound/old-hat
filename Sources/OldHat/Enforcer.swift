import AppKit
import OldHatCore
import SwiftUI

/// Watches for launches and stops apps that are past their deadline.
///
/// macOS only lets Apple-approved Endpoint Security clients veto a launch outright, so this kills
/// the process as soon as Launch Services announces it, normally before it draws a window.
@MainActor
final class Enforcer {
    private let model: AppModel
    private var tokens: [NSObjectProtocol] = []
    private var observation: NSKeyValueObservation?
    private var handled: Set<pid_t> = []
    private var activity: NSObjectProtocol?
    private var endedPasses: [String: Date] = [:]
    private var windows: [String: NSWindow] = [:]

    init(model: AppModel) { self.model = model }

    func start() {
        // A blocked app that has just been updated opens, since opening it is what the user wanted.
        model.onInstallerOpened = { [weak self] in self?.close($0) } // don't cover Installer
        model.onInstalled = { [weak self] id in
            guard let self, windows[id] != nil else { return }
            close(id)
            if let app = model.apps.first(where: { $0.id == id }) { model.open(app) }
        }
        model.blocker.onBlocked = { [weak self] id in
            guard let self, let app = model.apps.first(where: { $0.id == id }) else { return }
            show(app)
        }
        // Without this, App Nap delays launch notifications while Old Hat sits idle.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching for app launches")
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willLaunchApplicationNotification, NSWorkspace.didLaunchApplicationNotification] {
            tokens.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                MainActor.assumeIsolated { self?.inspect(app) }
            })
        }
        // Menu bar and background apps don't post launch notifications; this list includes them.
        // Apps already open when Old Hat starts are left alone, so no unsaved work is lost.
        handled = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        observation = NSWorkspace.shared.observe(\.runningApplications, options: [.new, .old]) { [weak self] _, change in
            let added = change.newValue ?? [], removed = change.oldValue ?? []
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if change.kind == .removal { removed.forEach { self?.handled.remove($0.processIdentifier) } }
                    else { added.forEach { self?.inspect($0) } }
                }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.endExpiredPasses() }
        }
    }

    private func inspect(_ running: NSRunningApplication) {
        let pid = running.processIdentifier
        guard pid > 0, !handled.contains(pid), let url = running.bundleURL else { return }
        // Re-read from disk: the app may have been updated since the last scan.
        guard let app = model.appLaunched(at: url, id: running.bundleIdentifier), model.isBlocked(app) else { return }
        handled.insert(pid)
        if !running.forceTerminate() { kill(pid, SIGKILL) }
        show(app)
    }

    /// When an update window closes and the app still isn't updated, ask it to quit (it can still save).
    private func endExpiredPasses() {
        for (id, pass) in model.passes where pass.until <= Date() && endedPasses[id] != pass.until {
            endedPasses[id] = pass.until
            for r in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
                // Only copies opened during the window; anything open from before the deadline is left alone.
                let opened = pass.until.addingTimeInterval(-Double(AppModel.passMinutes) * 60 - 5)
                guard let url = r.bundleURL, let app = model.appLaunched(at: url, id: id), model.isBlocked(app),
                      r.launchDate.map({ $0 >= opened }) ?? true else { continue }
                r.terminate()
                show(app)
            }
        }
    }

    // MARK: Dialog

    func show(_ app: InstalledApp) {
        windows[app.id]?.close()
        let w = DialogPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.title = "\(app.name) is blocked"
        w.isOpaque = false
        w.backgroundColor = .clear // the view draws its own glass and shadow
        w.hasShadow = false
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.hidesOnDeactivate = false
        w.level = .modalPanel
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingController(rootView: BlockedView(
            model: model, app: app,
            update: { [weak self] in self?.close(app.id); self?.openToUpdate(app) },
            page: { [weak self] in self?.close(app.id); self?.model.openUpdatePage(app) },
            dismiss: { [weak self] in self?.close(app.id) },
            resized: { [weak w] size in
                DispatchQueue.main.async {
                    guard let w, size.height > 0, abs(w.frame.height - size.height) > 0.5 || abs(w.frame.width - size.width) > 0.5 else { return }
                    w.setFrame(NSRect(x: w.frame.midX - size.width / 2, y: w.frame.maxY - size.height, width: size.width, height: size.height), display: true)
                }
            }))
        host.sizingOptions = [] // resized below; letting SwiftUI drive a borderless panel recurses
        w.contentViewController = host
        windows[app.id] = w
        w.setContentSize(w.contentViewController!.view.fittingSize)
        w.center()
        // Offset from other open dialogs so none is hidden behind another.
        let step = CGFloat(windows.count - 1) * 28
        w.setFrameOrigin(NSPoint(x: w.frame.minX + step, y: w.frame.minY - step))
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        // Fresh data in case the deadline came from an old check.
        Task { await model.check([app]) }
    }

    private func close(_ id: String) { windows.removeValue(forKey: id)?.close() }

    private func openToUpdate(_ app: InstalledApp) {
        model.grantPass(app.id)
        model.open(app)
    }
}

/// Borderless panels refuse key status by default, which would disable Return and Escape.
private final class DialogPanel: NSPanel { override var canBecomeKey: Bool { true } }
