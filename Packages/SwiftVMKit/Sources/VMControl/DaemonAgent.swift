import Darwin
import Foundation
import GuestChannel
import SwiftVMProtocol

extension ControlClient {
    /// Start or replace a host only before the command is sent. Retrying a request could
    /// start a machine or change a disk twice.
    public static var commandLine: Self {
        commandLine(until: .distantFuture)
    }

    public static func commandLine(until deadline: DispatchTime) -> Self {
        ControlClient { socket in
            do {
                return try DaemonAgent.connect(to: socket, until: deadline)
            } catch ControlSocketError.appNotRunning {
                guard DispatchTime.now() < deadline else { throw ControlSocketError.appNotRunning }
                return try DaemonAgent.current.startAndConnect(to: socket, until: deadline)
            }
        }
    }
}

public struct DaemonAgent {
    let program: String
    private let job: DaemonService
    var directory: URL { job.directory }
    var label: String { job.label }

    init(identity: AppIdentity, program: String, environment: [String: String]) {
        self.program = program
        job = DaemonService(identity: identity, environment: environment)
    }

    private var log: URL { directory.appending(path: "logs/daemon.log") }

    package var displayService: String { job.display }

    var propertyList: [String: Any] {
        var properties: [String: Any] = [
            "Label": label,
            "MachServices": [displayService: true],
            "ProgramArguments": [program, "daemon"],
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
            "StandardOutPath": log.path,
            "StandardErrorPath": log.path,
            // macOS caps this at 60 seconds. The daemon allows 55 for signal shutdown.
            "ExitTimeOut": 60,
        ]
        if job.customHome {
            properties["EnvironmentVariables"] = [ControlPaths.homeEnvironmentKey: directory.path]
        }
        // Repositories that were added are served whether or not anything of SwiftVM is opened. Without
        // one the daemon runs only while something needs it.
        if let runners = try? RunnerSettings(directory: directory), !runners.repositories.isEmpty {
            properties["RunAtLoad"] = true
            properties["KeepAlive"] = ["Crashed": true]
        }
        return properties
    }

    /// Where macOS looks for what to run at login. Tests have a folder of their own.
    var agents = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents")

    package static var current: Self {
        get throws {
            guard let executable = Bundle.main.executablePath, let path = realpath(executable, nil) else {
                throw Problem("Couldn't find this tool's own path.")
            }
            defer { free(path) }
            return Self(identity: .current, program: String(cString: path), environment: ProcessInfo.processInfo.environment)
        }
    }

    struct Problem: Error, LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { ShownText.line(message, limit: 4096) }
    }

    func startAndConnect(to socket: URL, until commandDeadline: DispatchTime) throws -> Int32 {
        do {
            let started = Date()
            let deadline = min(commandDeadline, DispatchTime.now() + 15)
            let plist = try install()
            var oldPID = try start(plist: plist)
            // Every tenth of a second during startup, try the socket and check launchd only
            // while we're waiting for an existing process to exit.
            while DispatchTime.now() < deadline {
                do {
                    return try ControlSocket.connect(to: socket)
                } catch ControlSocketError.appNotRunning {
                    try retryStart(plist: plist, waitingFor: &oldPID)
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            let reason = startupError(since: started) ?? "The daemon didn't accept a connection before the timeout."
            throw Problem(reason)
        } catch {
            throw Problem("Couldn't start the SwiftVM daemon. \(error.localizedDescription) See \(log.path).")
        }
    }

    /// Only show a diagnostic from this launch. The log can span many launches and grow without bound.
    private func startupError(since start: Date) -> String? {
        guard let info = try? log.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
              info.isRegularFile == true, let modified = info.contentModificationDate, modified >= start,
              let size = info.fileSize, let file = try? FileHandle(forReadingFrom: log) else { return nil }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: UInt64(max(0, size - 4096)))) != nil,
              let bytes = try? file.read(upToCount: 4096) else { return nil }
        let last = String(decoding: bytes, as: UTF8.self).split(separator: "\n").last
        guard let last, last.hasPrefix("swiftvm: ") else { return nil }
        return String(last.dropFirst("swiftvm: ".count))
    }

    private var domain: String { "gui/\(getuid())" }
    private var service: String { "\(domain)/\(label)" }

    func loadedJob() throws -> (program: String, pid: pid_t?, hasDisplay: Bool)? {
        let job = try launchctl(["print", service])
        guard job.ok else { return nil }
        let fields = job.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        func value(_ key: String) -> String? {
            let prefix = "\(key) = "
            return fields.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
        guard let program = value("program") else { throw Problem("Couldn't find the program for \(label).") }
        let hasDisplay = fields.contains { $0.hasPrefix("\"\(displayService)\" =") }
        guard let rawPID = value("pid") else { return (program, nil, hasDisplay) }
        guard let pid = pid_t(rawPID), pid > 0 else { throw Problem("Couldn't identify the process for \(label).") }
        return (program, pid, hasDisplay)
    }

    /// Writes the job for launchd, unless it is there as it should be. launchd reads it at the next login,
    /// or when the job is loaded, so a daemon can do this to its own without being stopped.
    @discardableResult
    package func install() throws -> URL {
        let files = FileManager.default
        let plist = agents.appending(path: "\(label).plist")
        try files.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.createDirectory(at: agents, withIntermediateDirectories: true)
        let installed = NSDictionary(contentsOf: plist)
        let arguments = installed?["ProgramArguments"] as? [String]
        let services = installed?["MachServices"] as? [String: Bool]
        let properties = propertyList
        if arguments?.first != program || services?[displayService] != true
            || installed?["RunAtLoad"] as? Bool != properties["RunAtLoad"] as? Bool
            || installed?["KeepAlive"] as? [String: Bool] != properties["KeepAlive"] as? [String: Bool] {
            try PropertyListSerialization.data(fromPropertyList: properties, format: .xml, options: 0).write(to: plist, options: .atomic)
        }

        return plist
    }

    func retryStart(plist: URL, waitingFor pid: inout pid_t?) throws {
        guard let oldPID = pid, try loadedJob()?.pid != oldPID else { return }
        pid = nil
        _ = try start(plist: plist)
    }

    func start(plist: URL) throws -> pid_t? {
        let bootstrap = try launchctl(["bootstrap", domain, plist.path])
        if !bootstrap.ok {
            guard let loaded = try loadedJob() else { throw Problem(bootstrap.output) }
            // A daemon can close its socket before exiting. Kickstart would do nothing,
            // and unloading it could interrupt a save.
            if let pid = loaded.pid { return pid }
            // launchd keeps the old path and service list even after the plist is replaced.
            if loaded.program != program || !loaded.hasDisplay {
                let removal = try launchctl(["bootout", service])
                guard removal.ok else { throw Problem(removal.output) }
                let replacement = try launchctl(["bootstrap", domain, plist.path])
                guard replacement.ok else { throw Problem(replacement.output) }
            }
        }
        let start = try launchctl(["kickstart", service])
        guard start.ok else { throw Problem(start.output) }
        return nil
    }

    var launchctl: ([String]) throws -> (ok: Bool, output: String) = runLaunchctl

    private static func runLaunchctl(_ arguments: [String]) throws -> (ok: Bool, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        let output = Pipe()
        task.standardOutput = output
        task.standardError = output
        try task.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (task.terminationStatus == 0, message.isEmpty ? "launchctl exited with status \(task.terminationStatus)." : message)
    }
}
