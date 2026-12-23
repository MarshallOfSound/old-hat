import AppKit
import Combine
import LaunchRules
import OldHatCore
import Security
import SystemExtensions

/// Turns on the system extension that stops overdue apps before they open, and keeps its list current.
///
/// `Enforcer` keeps running either way: it catches anything the extension doesn't know about, and is all
/// there is when the extension is off.
@MainActor
final class LaunchBlocker: NSObject, ObservableObject {
    enum State: Equatable { case off, starting, needsApproval, needsDiskAccess, on, failed(String) }

    @Published private(set) var state = State.off
    var onBlocked: ((_ app: String) -> Void)?

    /// Only builds signed with Apple's permission carry the extension; macOS refuses it in any other.
    static let isIncluded: Bool = {
        guard let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.system-extension.install" as CFString, nil) as? Bool == true else { return false }
        return Installer.team(at: Bundle.main.bundleURL) != nil && FileManager.default.fileExists(atPath: Bundle.main.bundlePath + "/Contents/Library/SystemExtensions/\(Blocker.extensionID).systemextension")
    }()

    private unowned let model: AppModel
    private var connection: NSXPCConnection?
    private var sent: [LaunchRule]?
    private var changes: AnyCancellable?
    private var turningOff = false

    init(model: AppModel) { self.model = model }

    func start() {
        guard Self.isIncluded else { return }
        changes = model.objectWillChange.debounce(for: .seconds(1), scheduler: DispatchQueue.main).sink { [weak self] in
            Task { await self?.sync() }
        }
        if model.settings.blockBeforeOpening { turnOn() }
    }

    /// Also run at every start, which is how a new version of the extension replaces the old one.
    func turnOn() {
        guard Self.isIncluded else { return }
        turningOff = false
        if state != .on { state = .starting }
        submit(.activationRequest(forExtensionWithIdentifier: Blocker.extensionID, queue: .main))
    }

    func turnOff() {
        guard Self.isIncluded else { return }
        turningOff = true
        Task {
            _ = await send([]) // lifts every block even if macOS keeps the extension until a restart
            disconnect()
            submit(.deactivationRequest(forExtensionWithIdentifier: Blocker.extensionID, queue: .main))
            state = .off
        }
    }

    /// Shows one state for design checks.
    func preview(_ s: State) { state = s }

    private func submit(_ r: OSSystemExtensionRequest) { r.delegate = self; OSSystemExtensionManager.shared.submitRequest(r) }

    // MARK: Rules

    /// Returns once the extension is using the current rules, so an app that was just allowed can be opened.
    func sync() async {
        guard state == .on else { return }
        let targets = model.blockable()
        let rules = await Task.detached { targets.compactMap(Self.rule) }.value
        if rules != sent, await send(rules) { sent = rules }
    }

    nonisolated private static func rule(_ t: AppModel.Blockable) -> LaunchRule? {
        guard let program = Bundle(url: t.app.url)?.executableURL, let path = realPath(program) else { return nil }
        let hashes = Blocker.buildHashes(t.app.url)
        // An unsigned app has nothing exact to match; Enforcer handles it.
        return hashes.isEmpty ? nil : LaunchRule(app: t.app.id, executable: path, cdhashes: hashes, from: t.deadline, exceptUntil: t.passUntil)
    }

    nonisolated private static func realPath(_ u: URL) -> String? {
        guard let p = realpath(u.path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    // MARK: Connection

    private func connect() -> NSXPCConnection? {
        if let connection { return connection }
        guard let team = Installer.team(at: Bundle.main.bundleURL) else { return nil }
        let c = NSXPCConnection(machServiceName: Blocker.service(team: team), options: .privileged)
        c.setCodeSigningRequirement(Blocker.requirement(Blocker.extensionID, team: team))
        c.remoteObjectInterface = NSXPCInterface(with: BlockerControl.self)
        c.exportedInterface = NSXPCInterface(with: BlockerEvents.self)
        c.exportedObject = Listener { [weak self] app in Task { @MainActor in self?.onBlocked?(app) } }
        let id = ObjectIdentifier(c)
        let lost: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, self.connection.map(ObjectIdentifier.init) == id else { return }
                self.disconnect()
                if self.state == .on { await self.waitUntilReady() } // it restarted, or was updated
            }
        }
        c.interruptionHandler = lost; c.invalidationHandler = lost
        c.resume()
        connection = c
        return c
    }

    private func disconnect() {
        let c = connection
        connection = nil; sent = nil
        c?.invalidate()
    }

    private func call<T: Sendable>(_ failure: T, _ body: @escaping (BlockerControl, @escaping @Sendable (T) -> Void) -> Void) async -> T {
        guard let c = connect() else { return failure }
        return await withCheckedContinuation { k in
            // XPC calls exactly one of the two.
            guard let p = c.remoteObjectProxyWithErrorHandler({ _ in k.resume(returning: failure) }) as? BlockerControl else { return k.resume(returning: failure) }
            body(p) { k.resume(returning: $0) }
        }
    }

    private func send(_ rules: [LaunchRule]) async -> Bool {
        guard let json = try? JSONEncoder().encode(rules) else { return false }
        return await call("unreachable" as String?) { $0.replaceRules(json, reply: $1) } == nil
    }

    /// Full Disk Access can be granted at any time, so this keeps asking while the setting is on.
    private func waitUntilReady() async {
        var misses = 0
        while model.settings.blockBeforeOpening, !turningOff {
            let answer = await call(nil as String?) { p, done in p.state { done($0) } }
            switch answer.flatMap(BlockerState.init) {
            case .ready: state = .on; sent = nil; return await sync()
            case .notPermitted: state = .needsDiskAccess
            case .notEntitled: return state = .failed("macOS didn't accept this copy of Old Hat's blocker.")
            case .failed, nil:
                misses += 1
                if misses > 10 { return state = .failed("The blocker isn't responding.") }
                disconnect()
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func openApprovalSettings() {
        let page = state == .needsDiskAccess ? "com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles" : "com.apple.LoginItems-Settings.extension"
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:\(page)")!)
    }
}

private final class Listener: NSObject, BlockerEvents {
    private let onBlocked: @Sendable (String) -> Void
    init(_ f: @escaping @Sendable (String) -> Void) { onBlocked = f }
    func blocked(app: String) { onBlocked(app) }
}

extension LaunchBlocker: OSSystemExtensionRequestDelegate {
    nonisolated func request(_: OSSystemExtensionRequest, actionForReplacingExtension old: OSSystemExtensionProperties, withExtension new: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }

    nonisolated func requestNeedsUserApproval(_: OSSystemExtensionRequest) { MainActor.assumeIsolated { state = .needsApproval } }

    nonisolated func request(_: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        MainActor.assumeIsolated {
            guard !turningOff else { return }
            if result == .willCompleteAfterReboot { state = .failed("Restart your Mac to finish turning this on.") } else { Task { await waitUntilReady() } }
        }
    }

    nonisolated func request(_: OSSystemExtensionRequest, didFailWithError error: Error) {
        MainActor.assumeIsolated { if !turningOff { state = .failed(error.localizedDescription) } }
    }
}
