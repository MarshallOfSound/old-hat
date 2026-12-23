import AppKit
import Combine
import OldHatCore
import SwiftUI
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static let model = AppModel()
    lazy var enforcer = Enforcer(model: Self.model)
    private var settingsWindow: NSWindow?
    private var titleUpdates: AnyCancellable?

    func applicationDidFinishLaunching(_: Notification) {
        // OLDHAT_DEMO=settings|blocker|app|macos|dialog|update|verify shows one surface for design checks, without enforcing.
        if let demo = ProcessInfo.processInfo.environment["OLDHAT_DEMO"] { return runDemo(demo) }
        enforcer.start()
        Self.model.start()
        if ProcessInfo.processInfo.environment["OLDHAT_HOME"] == nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        }
    }

    private func runDemo(_ what: String) {
        Task { @MainActor in
            if !["verify", "approve", "reopen", "self"].contains(what) { await Self.model.checkAll() }
            let first = Self.model.outdated.first
            switch what {
            case "dialog": if let first { enforcer.show(first) }
            case "verify": // is OLDHAT_NEW acceptable as an update to OLDHAT_OLD?
                let e = ProcessInfo.processInfo.environment
                let new = URL(filePath: e["OLDHAT_NEW"] ?? ""), old = URL(filePath: e["OLDHAT_OLD"] ?? "")
                do {
                    if new.pathExtension == "pkg", let app = InstalledApp.read(old) { try await Installer(app: app, download: new) { _ in }.verifyPackage(new) }
                    else { try Installer.checkSignature(of: new, matches: old) }
                    print("accepted")
                }
                catch { print("refused:", error.localizedDescription) }
                exit(0)
            case "update": // needs OLDHAT_SCAN, so a check can never replace a real app
                guard ProcessInfo.processInfo.environment["OLDHAT_SCAN"] != nil, let first else { exit(2) }
                print(first.name, first.version.display, "->", Self.model.records[first.id]?.downloadURL ?? "no link", Self.model.route(first).map { "\($0)" } ?? "none")
                Self.model.update(first)
                var last = ""
                while let p = Self.model.phases[first.id] {
                    let t = progressText(p).filter { !$0.isNumber }
                    if t != last { print(t); last = t }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                print("result:", Self.model.failures[first.id]?.localizedDescription ?? "installed \(InstalledApp.read(first.url)?.version.display ?? "?")")
                exit(0)
            case "approve": // shows the approval prompt for a package that doesn't exist, so nothing is installed
                print("method:", SilentInstall.method.map(\.rawValue) ?? "none")
                print("outcome:", await SilentInstall.run(URL(filePath: "/nonexistent.pkg"), sha256: "-", team: "-", name: "a test (nothing is installed)")); exit(0)
            case "reopen": // opens OLDHAT_OLD the way Old Hat does after installing its package
                if let app = InstalledApp.read(URL(filePath: ProcessInfo.processInfo.environment["OLDHAT_OLD"] ?? "")) { await Self.model.reopen(app, afterPackage: true) }
                exit(0)
            case "self": // checks for, then tries to install, a new version of this copy
                let u = Self.model.updater
                await u.check(); print("found:", u.available?.version.description ?? "nothing", u.state)
                await u.install(); print("after install:", u.state); exit(0)
            case "blocker": Self.model.blocker.preview(.needsApproval); openSettings(.policy)
            case "macos": openSettings(.app(InstalledApp.systemID))
            case "app": openSettings(first.map { .app($0.id) } ?? .policy)
            default: openSettings(.policy)
            }
        }
    }

    func openSettings(_ pane: Pane) {
        Self.model.pane = pane
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(model: Self.model))
            host.sceneBridgingOptions = .toolbars
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            w.setContentSize(NSSize(width: 820, height: 620))
            w.center()
            settingsWindow = w
            titleUpdates = Self.model.$pane.sink { [weak w] pane in
                if case .app(let id) = pane { w?.title = Self.model.apps.first { $0.id == id }?.name ?? "Old Hat" } else { w?.title = "Policy" }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}

struct OldHatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject var model = AppDelegate.model
    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model) { delegate.openSettings($0) }
        } label: {
            Image(nsImage: model.blockedCount > 0 ? HatIcon.blocking : model.outdated.isEmpty ? HatIcon.calm : HatIcon.waiting)
                .accessibilityLabel(model.outdated.isEmpty ? "Old Hat: up to date" : "Old Hat: \(model.outdated.count) apps need updating")
        }
        .menuBarExtraStyle(.window)
    }
}

/// `OldHat --check` prints every app's status.
@MainActor func printStatus() async {
    let m = AppDelegate.model
    await m.checkAll()
    for a in m.apps {
            let r = m.records[a.id], s = m.status(a)
            let state = switch s { case .unknown: "unknown"; case .current: "current"; case .due(let v, _): "DUE \(v)"; case .overdue(let v, _): "OVERDUE \(v)" }
            print([a.name, a.version.display, state, "\(m.mode(a.id))", r?.source ?? "-", r?.error ?? ""].joined(separator: " | "))
    }
}

let args = CommandLine.arguments
if args.contains("--check") {
    NSApplication.shared.setActivationPolicy(.accessory)
    Task { @MainActor in await printStatus(); exit(0) }
    NSApplication.shared.run()
} else {
    OldHatApp.main()
}
