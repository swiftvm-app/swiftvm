import Darwin
import Foundation
import SwiftVMProtocol

extension DaemonAgent {
    // When the CLI runs through a symlink, Bundle.main can point outside the host bundle.
    package static let programVersion: String = {
        let host = Bundle.main.executableURL.flatMap(AppIdentity.appBundle(containing:)).flatMap(Bundle.init(url:))
        return host?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
    }()

    enum Upgrade: Equatable {
        case keep, deferred, replace(waitForApp: Bool)
    }

    /// The daemon checks for active guests, creations and file work and closes the start gate
    /// in one step. A separate list request could go stale before the quit reached it.
    static func upgrade(tool: String, daemon: ProtocolHello, stopIfIdle: () throws -> Bool) rethrows -> Upgrade {
        guard tool != daemon.programVersion, tool != "development", daemon.programVersion != "development" else { return .keep }
        let local = tool.components(separatedBy: "-beta.")
        let remote = daemon.programVersion.components(separatedBy: "-beta.")
        switch local[0].compare(remote[0], options: .numeric) {
        case .orderedAscending: return .keep
        case .orderedDescending: break
        case .orderedSame:
            // A release follows every beta of the same version.
            guard remote.count == 2, local.count == 1 || local[1].compare(remote[1], options: .numeric) == .orderedDescending
            else { return .keep }
        }
        guard try stopIfIdle() else { return .deferred }
        return .replace(waitForApp: daemon.offers(ControlRequest.Command.open.rawValue))
    }

    static func connect(to socket: URL, until deadline: DispatchTime, reportingStatus: Bool = false) throws -> Int32 {
        var descriptor = try ControlSocket.connect(to: socket)
        do {
            // An older app can still be hosting in process. Never send it an upgrade quit.
            guard try Host.connected(to: descriptor).isDaemon else { return descriptor }
            let timer = try handshakeTimer(for: descriptor, until: deadline)
            defer { timer.cancel() }
            let daemon = try hello(over: descriptor)
            let decision = try upgrade(tool: programVersion, daemon: daemon) {
                guard daemon.offers(ControlRequest.Command.quit.rawValue) else {
                    throw Problem("SwiftVM \(daemon.programVersion) doesn't support stopping the daemon.")
                }
                return try stop(over: descriptor).ok
            }
            switch decision {
            case .keep: break
            case .deferred:
                if reportingStatus {
                    let message = "swiftvm: The daemon is busy. The next command when idle will upgrade it to \(programVersion).\n"
                    FileHandle.standardError.write(Data(message.utf8))
                }
            case .replace(let waitForApp):
                let replacement = try current.startAndConnect(to: socket, until: deadline)
                close(descriptor)
                descriptor = replacement
                if waitForApp { try waitForWindowClient(over: descriptor, until: deadline) }
            }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    /// An upgrade drops the app's subscription. If it was offering windows, check hello
    /// every tenth of a second for up to three seconds so the first command can be open.
    private static func waitForWindowClient(over socket: Int32, until deadline: DispatchTime) throws {
        let limit = min(deadline, .now() + 3)
        let timer = try handshakeTimer(for: socket, until: deadline)
        defer { timer.cancel() }
        while DispatchTime.now() < limit {
            if try hello(over: socket).offers(ControlRequest.Command.open.rawValue) { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private static func handshakeTimer(for socket: Int32, until deadline: DispatchTime) throws -> DispatchSourceTimer {
        // Bound the handshake even for a silent daemon. The timer owns its own descriptor so
        // cancellation can never interrupt a later connection that reused the original number.
        guard fcntl(socket, F_SETNOSIGPIPE, 1) == 0 else { throw ControlSocketError.system("configure control socket", errno) }
        let pending = fcntl(socket, F_DUPFD_CLOEXEC, 0)
        guard pending >= 0 else { throw ControlSocketError.system("duplicate control socket", errno) }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global())
        timer.setEventHandler { shutdown(pending, SHUT_RDWR) }
        timer.setCancelHandler { close(pending) }
        timer.schedule(deadline: min(deadline, .now() + 15))
        timer.activate()
        return timer
    }

    private static func hello(over socket: Int32) throws -> ProtocolHello {
        let response = try ControlClient().exchange(.hello(name: "swiftvm"), over: socket)
        guard response.ok, let hello = response.hello else {
            throw Problem(response.error ?? "The daemon didn't report its protocol version.")
        }
        guard hello.oldestClientVersion <= ProtocolHello.currentVersion, ProtocolHello.currentVersion <= hello.protocolVersion else {
            throw Problem("SwiftVM \(hello.programVersion) doesn't support protocol version \(ProtocolHello.currentVersion).")
        }
        return hello
    }
}
