import ApplicationServices
import Foundation
import GuestChannel

/// What macOS lets this program do, and so every command it runs: macOS holds the program that started
/// a command answerable for what the command does.
enum MacAccess {
    /// `swiftvm-agent access <check|ask> <access>`: a process of its own, because macOS can go on giving
    /// one that runs the answer it got first.
    static let mode = "access"

    static func isAllowed(_ access: GuestJob.Permission.Access) -> Bool {
        run("check", access)
    }

    /// Asks the system, which is what puts this program on the settings' list for `access`, or among what
    /// the list offers to add. There is no asking for Full Disk Access.
    static func ask(_ access: GuestJob.Permission.Access) {
        if access == .accessibility {
            var options: [String: Any] = ["AXTrustedCheckOptionPrompt": true]
            if let (target, all) = everyApplication() {
                options[target] = all
            }
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        } else if access == .screenRecording {
            _ = run("ask", access)
        }
    }

    /// What the process of its own does. Returns the status to exit with: 0 when the access is allowed.
    static func answer(_ arguments: [String]) -> Int32 {
        guard arguments.count == 2, let access = GuestJob.Permission.Access(rawValue: arguments[1]) else { return 64 }
        switch access {
        case .accessibility:
            return isTrustedForEveryApplication() ? 0 : 1
        case .screenRecording:
            if arguments[0] == "ask" { return CGRequestScreenCaptureAccess() ? 0 : 1 }
            return CGPreflightScreenCaptureAccess() ? 0 : 1
        case .fullDiskAccess:
            // There is nothing to ask. Whether this file opens is the answer.
            let descriptor = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
            guard descriptor >= 0 else { return 1 }
            close(descriptor)
            return 0
        }
    }

    /// Whether macOS lets this program use every application. From 27.3 one that was let use only some
    /// of them passes `AXIsProcessTrusted()` as well.
    private static func isTrustedForEveryApplication() -> Bool {
        guard let (target, all) = everyApplication() else { return AXIsProcessTrusted() }
        return AXIsProcessTrustedWithOptions([target: all] as CFDictionary)
    }

    /// The option that asks about every application, and its value, where the system has them. They are
    /// looked up as the program runs: the SDK it is built with may be older than macOS 27.3.
    private static func everyApplication() -> (String, String)? {
        func constant(_ name: String) -> String? {
            // `RTLD_DEFAULT`, which Swift doesn't import.
            dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)?.assumingMemoryBound(to: CFString.self).pointee as String?
        }
        guard let target = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let all = constant("kAXTrustedCheckTargetAllApplications")
        else { return nil }
        return (target, all)
    }

    private static func run(_ action: String, _ access: GuestJob.Permission.Access) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: MacSystem.programPath)
        process.arguments = [mode, action, access.rawValue]
        do {
            try process.run()
        } catch {
            AgentLog.note("Couldn't ask macOS about \(access.rawValue): \(error.localizedDescription)")
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
