import Darwin
import Foundation
import GuestChannel
import SwiftVMProtocol

extension DaemonAgent {
    /// Ask the kernel who owns this connection. The app and a daemon started in a terminal
    /// can both answer without any job loaded in launchd.
    struct Host {
        let pid: pid_t
        let program: String
        var isDaemon: Bool { URL(fileURLWithPath: program).lastPathComponent == "swiftvm" }

        static func connected(to socket: Int32) throws -> Self {
            var peer: pid_t = 0
            var size = socklen_t(MemoryLayout.size(ofValue: peer))
            guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0 else {
                throw ControlSocketError.system("identify the SwiftVM host", errno)
            }
            var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
            var length = proc_pidpath(peer, &buffer, UInt32(buffer.count))
            // An update can unlink the running executable. Trust launchd's path only for
            // the job whose PID the kernel identified on this connection.
            if length <= 0, errno == ENOENT {
                if let job = try current.loadedJob(), job.pid == peer {
                    return Self(pid: peer, program: job.program)
                }
                length = proc_name(peer, &buffer, UInt32(buffer.count))
            }
            guard length > 0 else { throw ControlSocketError.system("locate the SwiftVM host", errno) }
            return Self(pid: peer, program: String(decoding: buffer.prefix(Int(length)), as: UTF8.self))
        }
    }

    public static func status() throws -> String {
        let agent = try current
        let host: Host?
        do {
            let socket = try connect(to: ControlPaths.socket, until: .distantFuture, reportingStatus: true)
            defer { close(socket) }
            host = try Host.connected(to: socket)
        } catch ControlSocketError.appNotRunning {
            // A daemon that is suspending machines on SIGTERM has already removed its socket.
            host = try agent.loadedJob().flatMap { job in job.pid.map { Host(pid: $0, program: job.program) } }
        }
        var lines = [host?.isDaemon == true ? "Daemon: running" : "Daemon: not running"]
        if host?.isDaemon == false { lines.append("App: running") }
        lines.append("PID: \(host.map { String($0.pid) } ?? "-")")
        lines.append("Program: \(ShownText.line(host?.program ?? agent.program, limit: 4096))")
        lines.append("Data folder: \(ShownText.line(agent.directory.path, limit: 4096))")
        lines.append("Label: \(agent.label)")
        return lines.joined(separator: "\n")
    }

    public static func stop() throws {
        let socket: Int32
        do {
            socket = try ControlSocket.connect(to: ControlPaths.socket)
        } catch ControlSocketError.appNotRunning {
            if try current.loadedJob()?.pid != nil {
                throw Problem("The SwiftVM daemon is starting or shutting down.")
            }
            throw Problem("The SwiftVM daemon is not running.")
        }
        defer { close(socket) }
        guard try Host.connected(to: socket).isDaemon else {
            throw Problem("The app is hosting these machines. Use swiftvm quit to quit it.")
        }
        let response = try stop(over: socket)
        guard response.ok else { throw Problem(response.error ?? "The daemon couldn't quit.") }
    }

    static func stop(over socket: Int32) throws -> ControlResponse {
        var request = ControlRequest(command: .quit)
        request.daemonOnly = true
        let response = try ControlClient().exchange(request, over: socket)
        guard response.ok else { return response }
        // The reply precedes shutdown. Wait for the daemon to close this connection so the next
        // command can take the library immediately.
        var event = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        let result = poll(&event, 1, 15_000)
        guard result >= 0 else { throw ControlSocketError.system("wait for the daemon to quit", errno) }
        guard result > 0 else { throw Problem("The daemon hasn't finished quitting after 15 seconds.") }
        return response
    }
}
