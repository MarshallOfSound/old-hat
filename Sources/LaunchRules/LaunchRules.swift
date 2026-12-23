import Foundation
import Security

/// One exact build of one app that mustn't open after its deadline.
public struct LaunchRule: Codable, Equatable, Sendable {
    public var app: String           // bundle identifier
    public var executable: String    // real path of the app's main program
    public var cdhashes: Set<String> // identifies this exact build, so an updated copy never matches
    public var from: Date
    public var exceptUntil: Date?    // a pass to open it and update
    public init(app: String, executable: String, cdhashes: Set<String>, from: Date, exceptUntil: Date? = nil) {
        self.app = app; self.executable = executable; self.cdhashes = cdhashes; self.from = from; self.exceptUntil = exceptUntil
    }
}

/// Every user's rules. Each user's copy of Old Hat replaces only its own.
public struct RuleBook: Codable, Equatable, Sendable {
    public private(set) var users: [UInt32: [LaunchRule]] = [:]
    public init() {}

    public static let maxRules = 2000, maxBytes = 2 << 20

    public enum Problem: Error { case tooMany, badRule }

    public mutating func replace(_ rules: [LaunchRule], for user: UInt32) throws {
        guard rules.count <= Self.maxRules else { throw Problem.tooMany }
        guard rules.allSatisfy(Self.isSafe) else { throw Problem.badRule }
        users[user] = rules.isEmpty ? nil : rules
    }

    /// Only a program inside an app can be blocked, and never part of macOS, so no list, however it
    /// got here, can stop the Mac from starting or logging in.
    static func isSafe(_ r: LaunchRule) -> Bool {
        r.executable.hasPrefix("/") && r.executable.contains(".app/Contents/MacOS/") && !r.executable.contains("/../")
            && r.executable.utf8.count < 1024 // PATH_MAX
            && !["/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/"].contains { r.executable.hasPrefix($0) }
            && !r.app.hasPrefix("com.apple.") && !r.cdhashes.isEmpty
    }

    /// The programs worth being asked about. Nothing else on the Mac is ever held up.
    public var executables: Set<String> { Set(users.values.joined().map(\.executable)) }

    /// The rule that stops this launch, or nil to let it open. Anything unrecognised opens.
    public func blocking(executable: String, cdhash: String, user: UInt32, now: Date) -> LaunchRule? {
        users[user]?.first {
            $0.executable == executable && $0.cdhashes.contains(cdhash) && now >= $0.from && !($0.exceptUntil.map { now < $0 } ?? false)
        }
    }
}

/// What the app may ask of the blocker.
@objc public protocol BlockerControl {
    /// Replaces the calling user's rules (JSON `[LaunchRule]`). Replies with nil once they're in force.
    func replaceRules(_ json: Data, reply: @escaping (String?) -> Void)
    /// Replies with a `BlockerState` raw value.
    func state(reply: @escaping (String) -> Void)
}

/// What the blocker tells the app.
@objc public protocol BlockerEvents {
    func blocked(app: String)
}

public enum BlockerState: String, Sendable { case ready, notPermitted, notEntitled, failed }

public enum Blocker {
    public static let appID = "app.oldhat.mac", extensionID = "app.oldhat.mac.blocker"
    /// The name macOS gives an Endpoint Security extension that doesn't choose its own.
    public static func service(team: String) -> String { "\(team).\(extensionID).xpc" }
    /// Accepts only a program with this identifier, signed by this developer.
    public static func requirement(_ id: String, team: String) -> String {
        "anchor apple generic and identifier \"\(id)\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[subject.OU] = \"\(team)\""
    }
    public static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 { bytes.map { String(format: "%02x", $0) }.joined() }

    /// The code directory hash of every version of the program in a universal app, since any may be the one that
    /// runs. arm64e has to be asked for by name: macOS prefers it, but it isn't what "arm64" finds.
    public static func buildHashes(_ app: URL) -> Set<String> {
        var out: Set<String> = []
        for (type, subtype) in [(CPU_TYPE_ARM64, CPU_SUBTYPE_ARM64_ALL), (CPU_TYPE_ARM64, CPU_SUBTYPE_ARM64E), (CPU_TYPE_X86_64, CPU_SUBTYPE_X86_64_ALL), (CPU_TYPE_X86_64, CPU_SUBTYPE_X86_64_H)] {
            var code: SecStaticCode?, info: CFDictionary?
            let which = [kSecCodeAttributeArchitecture as String: type, kSecCodeAttributeSubarchitecture as String: subtype] as CFDictionary
            guard SecStaticCodeCreateWithPathAndAttributes(app as CFURL, [], which, &code) == errSecSuccess, let code,
                  SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { continue }
            out.insert(hex(hash))
        }
        return out
    }
}
