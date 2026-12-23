import EndpointSecurity
import Foundation
import LaunchRules
import os

// Runs as root, as a system extension. macOS asks it before opening any app that Old Hat has a rule for, and it
// says yes or no from a list in memory. It opens nothing, downloads nothing and reads no other files.

let log = Logger(subsystem: Blocker.extensionID, category: "blocker")

/// This program's own Team ID. Only an app signed by the same developer may talk to it.
let team: String? = {
    var me: SecCode?, still: SecStaticCode?, info: CFDictionary?
    guard SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &still) == errSecSuccess, let still else { return nil }
    SecCodeCopySigningInformation(still, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
    return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
}()

/// The rules, kept on disk so that they still apply after a restart, before anyone opens Old Hat.
final class Store: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: RuleBook())
    private let folder = URL(filePath: "/Library/Application Support/Old Hat")
    private var file: URL { folder.appending(path: "rules.json") }

    init() {
        guard let d = try? Data(contentsOf: file), d.count <= RuleBook.maxBytes, let saved = try? JSONDecoder().decode(RuleBook.self, from: d) else { return }
        // Goes through the same checks as a new list.
        var book = RuleBook()
        for (user, rules) in saved.users { try? book.replace(rules, for: user) }
        lock.withLock { [book] in $0 = book }
    }
    var book: RuleBook { lock.withLock { $0 } }
    func replace(_ rules: [LaunchRule], for user: UInt32) throws {
        let book = try lock.withLock { b in try b.replace(rules, for: user); return b }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            try JSONEncoder().encode(book).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { log.error("Couldn't save the rules: \(error.localizedDescription, privacy: .public)") }
    }
}

/// The connection to macOS's Endpoint Security system.
final class Gate: @unchecked Sendable {
    private var client: OpaquePointer?
    private var watched: Set<String> = []
    private let queue = DispatchQueue(label: "gate")
    private let store: Store
    private(set) var state = BlockerState.failed
    var onBlock: ((_ app: String, _ user: UInt32) -> Void)?

    init(store: Store) { self.store = store }

    func start() {
        queue.sync {
            guard client == nil else { return }
            var c: OpaquePointer?
            let result = es_new_client(&c) { [unowned self] client, message in answer(client, message) }
            switch result {
            case ES_NEW_CLIENT_RESULT_SUCCESS: break
            case ES_NEW_CLIENT_RESULT_ERR_NOT_PERMITTED: state = .notPermitted; return // needs Full Disk Access
            case ES_NEW_CLIENT_RESULT_ERR_NOT_ENTITLED: state = .notEntitled; return
            default: state = .failed; log.error("es_new_client: \(result.rawValue)"); return
            }
            guard let c else { return }
            letAppsOpenIfWeStall(c)
            // Normally muting a path hides it. Inverted, only the listed paths are seen, so with no rules macOS
            // never asks about anything. The default list is cleared first, or it would be inverted too.
            guard es_unmute_all_target_paths(c) == ES_RETURN_SUCCESS,
                  es_invert_muting(c, ES_MUTE_INVERSION_TYPE_TARGET_PATH) == ES_RETURN_SUCCESS,
                  es_subscribe(c, [ES_EVENT_TYPE_AUTH_EXEC], 1) == ES_RETURN_SUCCESS else {
                es_delete_client(c); state = .failed; return
            }
            client = c; watched = []; state = .ready
            watch()
        }
    }

    func rulesChanged() { queue.sync { watch() } }

    private func watch() {
        guard let client else { return }
        let wanted = store.book.executables
        for p in watched.subtracting(wanted) { es_unmute_path(client, p, ES_MUTE_PATH_TYPE_TARGET_LITERAL) }
        for p in wanted.subtracting(watched) where es_mute_path(client, p, ES_MUTE_PATH_TYPE_TARGET_LITERAL) != ES_RETURN_SUCCESS {
            log.error("Couldn't watch \(p, privacy: .public)")
        }
        watched = wanted
    }

    /// macOS 27 can open the app if an answer is ever late. Before that it ends this process, which also lets
    /// the app open. Looked up by name because the macOS 26 SDK doesn't have it.
    private func letAppsOpenIfWeStall(_ c: OpaquePointer) {
        typealias SetMode = @convention(c) (OpaquePointer, UInt32) -> UInt32
        guard let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "es_set_deadline_miss_mode") else { return }
        let failOpen: UInt32 = 2 // ES_DEADLINE_MISS_MODE_FAIL_OPEN
        _ = unsafeBitCast(f, to: SetMode.self)(c, failOpen)
    }

    private func answer(_ client: OpaquePointer, _ message: UnsafePointer<es_message_t>) {
        guard message.pointee.event_type == ES_EVENT_TYPE_AUTH_EXEC else { return }
        let target = message.pointee.event.exec.target.pointee
        let path = target.executable.pointee.path
        let executable = path.data.map { String(decoding: UnsafeRawBufferPointer(start: $0, count: path.length), as: UTF8.self) } ?? ""
        let user = audit_token_to_ruid(target.audit_token)
        let rule = withUnsafeBytes(of: target.cdhash) { store.book.blocking(executable: executable, cdhash: Blocker.hex($0), user: user, now: Date()) }
        // Never cached: the answer changes when a deadline passes or an update is allowed.
        es_respond_auth_result(client, message, rule == nil ? ES_AUTH_RESULT_ALLOW : ES_AUTH_RESULT_DENY, false)
        if let rule { onBlock?(rule.app, user) }
    }
}

final class Server: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let store: Store, gate: Gate
    private let apps = OSAllocatedUnfairLock(uncheckedState: [ObjectIdentifier: NSXPCConnection]())

    init(store: Store, gate: Gate) {
        self.store = store; self.gate = gate
        super.init()
        gate.onBlock = { [weak self] app, user in
            DispatchQueue.global(qos: .userInitiated).async { self?.tell(app, user) }
        }
    }

    private func tell(_ app: String, _ user: UInt32) {
        for c in apps.withLockUnchecked({ Array($0.values) }) where c.effectiveUserIdentifier == user {
            (c.remoteObjectProxy as? BlockerEvents)?.blocked(app: app)
        }
    }

    func listener(_: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: BlockerControl.self)
        c.exportedObject = Session(user: c.effectiveUserIdentifier, store: store, gate: gate)
        c.remoteObjectInterface = NSXPCInterface(with: BlockerEvents.self)
        let id = ObjectIdentifier(c)
        c.invalidationHandler = { [weak self] in self?.apps.withLockUnchecked { $0[id] = nil } }
        apps.withLockUnchecked { $0[id] = c }
        c.resume()
        return true
    }
}

final class Session: NSObject, BlockerControl {
    private let user: UInt32, store: Store, gate: Gate
    init(user: UInt32, store: Store, gate: Gate) { self.user = user; self.store = store; self.gate = gate }

    func replaceRules(_ json: Data, reply: @escaping (String?) -> Void) {
        guard json.count <= RuleBook.maxBytes, let rules = try? JSONDecoder().decode([LaunchRule].self, from: json) else { return reply("The list couldn't be read.") }
        do { try store.replace(rules, for: user); gate.rulesChanged(); reply(nil) }
        catch { reply("The list was refused.") }
    }
    func state(reply: @escaping (String) -> Void) {
        gate.start() // Full Disk Access may have been turned on since the last try
        reply(gate.state.rawValue)
    }
}

guard let team else {
    log.fault("Not signed for distribution, so there's nobody to trust.")
    exit(1)
}
let store = Store(), gate = Gate(store: store)
gate.start()
let server = Server(store: store, gate: gate)
let listener = NSXPCListener(machServiceName: Blocker.service(team: team))
listener.setConnectionCodeSigningRequirement(Blocker.requirement(Blocker.appID, team: team))
listener.delegate = server
listener.resume()
dispatchMain()
