import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Installs a verified package without Installer's windows, approved with one prompt.
///
/// A Developer ID build asks with macOS's own administrator prompt. Ad hoc builds get a malware warning there,
/// so they use `sudo` where its Touch ID support is on (`pam_tid`), or else leave it to Installer.
enum SilentInstall {
    enum Outcome { case installed, notApproved, failed(String) }

    enum Method: String { case prompt, sudo }
    static var method: Method? {
        if let m = ProcessInfo.processInfo.environment["OLDHAT_APPROVAL"].flatMap(Method.init) { return m }
        return Installer.team(at: Bundle.main.bundleURL) != nil ? .prompt : sudoHasTouchID ? .sudo : nil
    }
    static var isAvailable: Bool { method != nil }

    private static var sudoHasTouchID: Bool {
        let on = ["/etc/pam.d/sudo_local", "/etc/pam.d/sudo"].contains { f in
            ((try? String(contentsOfFile: f, encoding: .utf8)) ?? "").split(separator: "\n")
                .contains { $0.range(of: #"^\s*auth\s+\S+\s+pam_tid\.so"#, options: .regularExpression) != nil }
        }
        // False with the lid closed or no finger enrolled.
        return on && LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    /// Runs as root. The package is copied somewhere only root can write and checked again there,
    /// so nothing can swap it between Old Hat's checks and the install.
    static let script = """
    PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH; umask 077
    echo OLDHAT:APPROVED
    [ "$(id -ru)$(id -u)" = 00 ] || [ -n "$4" ] || { echo "OLDHAT:Old Hat couldn't get permission to install."; exit 1; }
    d=$(mktemp -d "${4:-/private/var/root}/oldhat.XXXXXXXX") || exit 1
    trap 'rm -rf "$d"' EXIT
    cp "$1" "$d/update.pkg" || exit 1
    [ "$(shasum -a 256 < "$d/update.pkg" | cut -c1-64)" = "$2" ] || { echo "OLDHAT:The installer changed after it was checked."; exit 1; }
    pkgutil --check-signature "$d/update.pkg" | grep -Eq "^ *1\\. Developer ID Installer: .*\\($3\\)\\$" || { echo "OLDHAT:The installer isn't signed by the same developer."; exit 1; }
    spctl --assess --type install "$d/update.pkg" || { echo "OLDHAT:macOS doesn't trust this installer."; exit 1; }
    installer -pkg "$d/update.pkg" -target / || { echo "OLDHAT:The installer reported a problem."; exit 1; }
    echo OLDHAT:DONE
    """

    static func hash(_ file: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
    }

    static func run(_ package: URL, sha256: String, team: String, name: String) async -> Outcome {
        let args = ["-c", script, "oldhat", package.path, sha256, team]
        return await Task.detached {
            method == .prompt ? withPrompt(args, message: "Old Hat wants to install an update for \(name).") : withSudo(args)
        }.value
    }

    /// Shows macOS's administrator prompt, then runs the script with that one approval.
    private static func withPrompt(_ args: [String], message: String) -> Outcome {
        // Deprecated without a replacement for one-off installs, so Swift hides it.
        typealias Execute = @convention(c) (AuthorizationRef, UnsafePointer<CChar>, AuthorizationFlags,
                                            UnsafePointer<UnsafeMutablePointer<CChar>?>, UnsafeMutablePointer<UnsafeMutablePointer<FILE>?>?) -> OSStatus
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "AuthorizationExecuteWithPrivileges") else { return .failed("This macOS can't install packages for Old Hat.") }
        let execute = unsafeBitCast(symbol, to: Execute.self)
        var ref: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &ref) == errAuthorizationSuccess, let ref else { return .failed("macOS didn't show its approval prompt.") }
        defer { AuthorizationFree(ref, [.destroyRights]) } // one approval, one install

        let status: OSStatus = kAuthorizationRightExecute.withCString { right in
            kAuthorizationEnvironmentPrompt.withCString { key in
                message.withCString { text in
                    var item = AuthorizationItem(name: right, valueLength: 0, value: nil, flags: 0)
                    var note = AuthorizationItem(name: key, valueLength: strlen(text), value: UnsafeMutableRawPointer(mutating: text), flags: 0)
                    return withUnsafeMutablePointer(to: &item) { i in
                        withUnsafeMutablePointer(to: &note) { n in
                            var rights = AuthorizationRights(count: 1, items: i), environment = AuthorizationEnvironment(count: 1, items: n)
                            return AuthorizationCopyRights(ref, &rights, &environment, [.interactionAllowed, .extendRights, .preAuthorize], nil)
                        }
                    }
                }
            }
        }
        if status == errAuthorizationCanceled || status == errAuthorizationDenied { return .notApproved }
        guard status == errAuthorizationSuccess else { return .failed("macOS refused the approval (\(status)).") }

        // The tool starts with only its *effective* user as root, which sh would drop; zsh makes it fully root first.
        var argv: [UnsafeMutablePointer<CChar>?] = (["-f", "-c", #"UID=0; GID=0; exec /bin/sh "$@" 2>&1"#, "oldhat"] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pipe: UnsafeMutablePointer<FILE>?
        guard execute(ref, "/bin/zsh", [], &argv, &pipe) == errAuthorizationSuccess, let pipe else { return .failed("macOS wouldn't start the installer.") }
        defer { fclose(pipe) }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while case let n = fread(&buffer, 1, buffer.count, pipe), n > 0 { data.append(contentsOf: buffer[0..<n]) }
        return outcome(String(decoding: data, as: UTF8.self))
    }

    private static func withSudo(_ args: [String]) -> Outcome {
        let p = Process(), out = Pipe()
        p.executableURL = URL(filePath: "/usr/bin/sudo")
        // -k: ask every time. -S with no input: if the prompt is cancelled, sudo stops instead of waiting for
        // a typed password. (-A would do that too, but sudo then skips Touch ID.)
        p.arguments = ["-k", "-S", "/bin/sh"] + args
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = out
        do { try p.run() } catch { return .failed(error.localizedDescription) }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return outcome(text)
    }

    /// The script's own markers say how far it got; "DONE" is only printed after a successful install.
    private static func outcome(_ text: String) -> Outcome {
        let marks = text.split(separator: "\n").filter { $0.hasPrefix("OLDHAT:") }.map { String($0.dropFirst(7)) }
        guard marks.first == "APPROVED" else { return .notApproved }
        if marks.last == "DONE" { return .installed }
        NSLog("Old Hat: package install failed: \(text)")
        return .failed(marks.count > 1 ? marks[marks.count - 1] : "The installer reported a problem.")
    }
}
