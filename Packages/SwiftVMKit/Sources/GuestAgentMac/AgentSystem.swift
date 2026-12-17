import Foundation
import GuestChannel
import OpenDirectory

/// A request can't be carried out. Its text goes back to the app.
struct AgentFailure: Error, Sendable, Equatable {
    var message: String

    init(_ message: String) {
        self.message = message
    }
}

/// An account of the system, as far as running a command as it goes.
struct AgentAccount: Sendable, Equatable {
    var name: String
    var user: uid_t
    var group: gid_t
    var home: String
    var shell: String
}

/// What the agent knows about the system it runs in, and what it does to it.
protocol AgentSystem: Sendable {
    func describe() -> GuestSystem
    func hostName() -> String?
    /// The network cards that hold an address, with their addresses.
    func interfaces() -> [GuestInterface]
    /// Sets the clock to this time, in nanoseconds since 1970.
    func setClock(nanoseconds: Int64) throws
    /// Gives the system the time zone with this name in the time zone database.
    func setTimeZone(_ identifier: String) throws
    func shutDown() throws
    /// The account with this name, or without a name that of whoever is logged in at the screen.
    func account(named name: String?) throws -> AgentAccount
    /// What to start, program first, so that `command` runs as `account`.
    func launch(_ command: [String], as account: AgentAccount) -> [String]
    /// Starts the agent's half in the session of `user`, who is logged in at the screen without it.
    func startSession(for user: uid_t)
    /// Whether the system is locked against the Mac (``GuestFeature/lock``). Asked for every job.
    func isLocked() -> Bool
    /// Locks the system: SSH takes a password, and the agent takes no jobs.
    func lock() throws
    func unlock() throws
    /// Whether `password` is that of `account`, and the account administers the system.
    func isAdministrator(_ account: AgentAccount, password: String) -> Bool
}

/// macOS itself. Changing the clock, the time zone or the power takes root.
struct MacSystem: AgentSystem {
    /// A clock that is this close to the Mac's is left to the system's own time service.
    static let clockToleranceInNanoseconds: Int64 = 20_000_000

    init() {}

    func describe() -> GuestSystem {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let number = version.patchVersion == 0
            ? "\(version.majorVersion).\(version.minorVersion)"
            : "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        var names = utsname()
        uname(&names)
        return GuestSystem(
            id: "macos",
            name: "macOS",
            version: number,
            prettyName: "macOS \(number)",
            build: Self.systemText("kern.osversion"),
            kernel: Self.text(of: &names.release),
            architecture: Self.text(of: &names.machine)
        )
    }

    func hostName() -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        let isKnown = buffer.withUnsafeMutableBytes { bytes in
            gethostname(bytes.baseAddress!.assumingMemoryBound(to: CChar.self), bytes.count - 1) == 0
        }
        let name = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        return isKnown && !name.isEmpty ? name : nil
    }

    func interfaces() -> [GuestInterface] {
        NetworkInterfaces.current()
    }

    func setClock(nanoseconds: Int64) throws {
        let difference = nanoseconds - GuestProtocol.currentTimeInNanoseconds()
        guard abs(difference) > Self.clockToleranceInNanoseconds else { return }
        var time = timespec(tv_sec: Int(nanoseconds / 1_000_000_000), tv_nsec: Int(nanoseconds % 1_000_000_000))
        guard clock_settime(CLOCK_REALTIME, &time) == 0 else {
            throw AgentFailure("The clock couldn't be set: \(String(cString: strerror(errno))).")
        }
        let seconds = String(format: "%.3f", Double(abs(difference)) / 1e9)
        AgentLog.note("The clock was \(seconds) s \(difference > 0 ? "behind" : "ahead") and has been set.")
    }

    func setTimeZone(_ identifier: String) throws {
        guard TimeZoneName.isValid(identifier), TimeZone(identifier: identifier) != nil else {
            throw AgentFailure("“\(identifier.prefix(64))” isn't the name of a time zone.")
        }
        guard Self.currentTimeZone() != identifier else { return }
        // It grumbles on its error output even when it succeeds; its exit status tells the two apart.
        try Self.run("/usr/sbin/systemsetup", ["-settimezone", identifier], timeout: 20)
        AgentLog.note("The time zone is now \(identifier).")
    }

    /// The guest tools may be installed while someone is still logging in, after launchd has looked
    /// for what to start in the new session and before the installer sees who it is for.
    func startSession(for user: uid_t) {
        let job = "/Library/LaunchAgents/com.swiftvm.agent.session.plist"
        guard FileManager.default.fileExists(atPath: job) else { return }
        // A session that has it already says so, and nothing changes.
        if (try? Self.run("/bin/launchctl", ["bootstrap", "gui/\(user)", job], timeout: 10)) != nil {
            AgentLog.note("Started the guest tools in the session of user \(user), which was without them.")
        }
    }

    func shutDown() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/shutdown")
        process.arguments = ["-h", "now"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw AgentFailure("The system couldn't be told to shut down: \(error.localizedDescription)")
        }
        // Nobody waits for it: it doesn't come back, and takes this agent down with everything else
        // within the second. The app has to have its answer before that.
        AgentLog.note("Shutting down at the app's request.")
    }

    /// What makes this system locked. The SSH server reads it for every connection, as launchd starts one
    /// for each, so a lock holds for the next sign-in, and for as long as the file is there, whether the
    /// agent runs or not. Its existence is the lock: whoever administers the guest can take it away.
    static let lockFile = "/etc/ssh/sshd_config.d/000-swiftvm-lock.conf"
    /// The line of the SSH server's configuration that has it read files like the lock.
    static let sshConfigurationInclude = "Include /etc/ssh/sshd_config.d/*"

    static let lockFileContents = """
        # Written by SwiftVM's guest tools: this Mac is locked against the Mac it runs on.
        # Signing in over SSH takes the account's password. Unlock it with `swiftvm lock <machine> off`.
        PubkeyAuthentication no

        """

    func isLocked() -> Bool {
        FileManager.default.fileExists(atPath: Self.lockFile)
    }

    func lock() throws {
        // A lock that the SSH server doesn't read would say the system is locked when its keys still let anyone in.
        let configuration = (try? String(contentsOfFile: "/etc/ssh/sshd_config", encoding: .utf8)) ?? ""
        guard configuration.split(whereSeparator: \.isNewline).contains(where: {
            $0.trimmingCharacters(in: .whitespaces) == Self.sshConfigurationInclude
        }) else {
            throw AgentFailure("This Mac's SSH server doesn't read /etc/ssh/sshd_config.d, so it can't be made to ask for a password.")
        }
        guard FileManager.default.createFile(
            atPath: Self.lockFile, contents: Data(Self.lockFileContents.utf8), attributes: [.posixPermissions: 0o644]
        ) else {
            throw AgentFailure("\(Self.lockFile) couldn't be written.")
        }
        AgentLog.note("Locked against the Mac: SSH takes a password, and no jobs are taken.")
    }

    func unlock() throws {
        do {
            try FileManager.default.removeItem(atPath: Self.lockFile)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            throw AgentFailure("\(Self.lockFile) couldn't be removed: \(error.localizedDescription)")
        }
        AgentLog.note("Unlocked by the Mac, with an administrator's password.")
    }

    func isAdministrator(_ account: AgentAccount, password: String) -> Bool {
        guard let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeLocalNodes)),
              let user = try? node.record(withRecordType: kODRecordTypeUsers, name: account.name, attributes: nil),
              let administrators = try? node.record(withRecordType: kODRecordTypeGroups, name: "admin", attributes: nil),
              (try? user.verifyPassword(password)) != nil
        else { return false }
        return (try? administrators.isMemberRecord(user)) != nil
    }

    func account(named name: String?) throws -> AgentAccount {
        if let name {
            guard let account = Self.account(named: name) else {
                throw AgentFailure("This Mac has no account named “\(name.prefix(64))”.")
            }
            return account
        }
        guard let user = AgentSockets.consoleUser(), user != 0 else {
            throw AgentFailure("Nobody is logged in at this Mac's screen. Name the account to run the command as.")
        }
        guard let account = Self.account(of: user) else { throw AgentFailure("The user at this Mac's screen has no account.") }
        return account
    }

    /// The agent's own program, called another way (``RunAs``): it becomes the account, and then the
    /// command. A command for whoever is logged in at the screen is started inside their session, where
    /// it can open windows.
    func launch(_ command: [String], as account: AgentAccount) -> [String] {
        let inSession = account.user != 0 && account.user == AgentSockets.consoleUser()
        return [Self.programPath, RunAs.mode, account.name] + (inSession ? [RunAs.inSession] : []) + ["--"] + command
    }

    static let programPath = Bundle.main.executablePath ?? CommandLine.arguments[0]

    static func account(named name: String) -> AgentAccount? {
        account { entry, buffer, size, result in getpwnam_r(name, entry, buffer, size, result) }
    }

    static func account(of user: uid_t) -> AgentAccount? {
        account { entry, buffer, size, result in getpwuid_r(user, entry, buffer, size, result) }
    }

    /// Looks an account up in a way that is safe to do from several threads at once.
    private static func account(
        _ lookUp: (UnsafeMutablePointer<passwd>, UnsafeMutablePointer<CChar>, Int, UnsafeMutablePointer<UnsafeMutablePointer<passwd>?>) -> Int32
    ) -> AgentAccount? {
        var entry = passwd()
        var found: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16 * 1024)
        guard lookUp(&entry, &buffer, buffer.count, &found) == 0, found != nil else { return nil }
        return AgentAccount(
            name: String(cString: entry.pw_name), user: entry.pw_uid, group: entry.pw_gid,
            home: String(cString: entry.pw_dir), shell: String(cString: entry.pw_shell)
        )
    }

    // MARK: Private

    /// The time zone the system is in, by the name its clock file is linked under.
    static func currentTimeZone() -> String? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "/etc/localtime"),
              let range = target.range(of: "/zoneinfo/")
        else { return nil }
        return String(target[range.upperBound...])
    }

    /// Runs a command to its end. Fails with what it printed if it exits with an error or takes too long.
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws {
        let name = URL(fileURLWithPath: executable).lastPathComponent
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            throw AgentFailure("\(name) couldn't be run: \(error.localizedDescription)")
        }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            throw AgentFailure("\(name) didn't finish in \(Int(timeout)) seconds.")
        }
        guard process.terminationStatus == 0 else {
            // These tools say little; what they say fits in the pipe without anyone reading meanwhile.
            let said = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw AgentFailure(said.isEmpty ? "\(name) failed with status \(process.terminationStatus)." : String(said.prefix(500)))
        }
    }

    private static func systemText(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size + 1)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func text<Field>(of field: inout Field) -> String {
        withUnsafeBytes(of: &field) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

/// Names of time zones, as far as they can be told from their spelling.
enum TimeZoneName {
    /// Whether `identifier` is spelled like a name in the time zone database, such as `Europe/Berlin`,
    /// and nothing that a command would read as anything else.
    static func isValid(_ identifier: String) -> Bool {
        guard let first = identifier.first, first.isASCII, first.isLetter, identifier.utf8.count <= 64 else { return false }
        return !identifier.contains("..")
            && identifier.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/_+-".contains($0)) }
    }
}
