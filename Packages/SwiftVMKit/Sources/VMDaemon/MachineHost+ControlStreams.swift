import AgentControl
import Foundation
import GuestChannel
import SwiftVMProtocol
import VMControl
import VMCore

extension JSONValue {
    @concurrent func guestJob() async -> GuestJob? {
        try? JSONDecoder().decode(GuestJob.self, from: JSONEncoder().encode(self))
    }
}

extension MachineHost {
    /// Answers a request that turns its connection into a byte stream. With a yes comes what serves the
    /// stream once the answer has gone out.
    func openStream(_ request: ControlRequest) async -> (response: ControlResponse, stream: ControlServer.Stream?) {
        let job = await request.job?.guestJob()
        if request.job != nil, job == nil { return (.failure("The request couldn't be understood."), nil) }
        guard !isQuittingUnattended, !isClosingDown else { return (.failure("\(AppIdentity.current.name) is quitting."), nil) }
        if request.command == .subscribe {
            return (ControlResponse(ok: true), { connection in
                await StateSubscription(host: self, connection: connection).run(features: request.features ?? [])
            })
        }
        if request.command == .serveRunners {
            guard let runner = request.runner else { return (.failure("Missing the repositories to serve."), nil) }
            return (ControlResponse(ok: true), { connection in await self.serveRunners(runner, connection: connection) })
        }
        guard let identifier = request.machine else { return (.failure("Missing machine name."), nil) }
        guard let machine = findMachine(identifier) else { return (notFound(identifier), nil) }
        switch request.command {
        case .console:
            let (console, name) = (machine.console, machine.name)
            return (success(machine), { connection in await Self.serveConsole(console, name: name, connection: connection) })
        case .vsock:
            guard let port = request.port, port > 0 else { return (.failure("Missing port."), nil) }
            // The agent serves one connection, the app's. Another one would take its place. And what
            // the guest tools do in the guest is asked for by name, where it can be turned off.
            guard port != GuestAgent.port, port != GuestProtocol.jobPort else {
                return (.failure("Port \(port) is the line between SwiftVM and the guest tools, and not for anything else."), nil)
            }
            do {
                let guest = try await machine.connectToGuest(port: port)
                return (success(machine), { connection in
                    await ByteRelay.run(between: connection, and: guest.fileDescriptor)
                    try? guest.close()
                })
            } catch let error as VMError {
                return (.failure(error.localizedDescription), nil)
            } catch {
                return (.failure("Nothing in “\(machine.name)” answers on port \(port) of its socket device. (\(error.localizedDescription))"), nil)
            }
        case .job:
            guard var job else { return (.failure("Missing what to do in the guest."), nil) }
            // A command runs as the machine's own account unless another is named. Without either, the
            // guest tools take whoever is logged in at the guest's screen.
            if case .exec(var exec) = job, exec.user == nil, !machine.configuration.ssh.user.isEmpty {
                exec.user = machine.configuration.ssh.user
                job = .exec(exec)
            }
            do {
                let guest = try await machine.openJob(job)
                return (success(machine), { connection in
                    // The tool only stops sending by going away, which calls the job off. An agent
                    // that doesn't hang up after that is hung up on.
                    await ByteRelay.run(between: connection, and: guest.fileDescriptor, patienceAfterFirstEnds: Self.jobCallOffPatience)
                    try? guest.close()
                })
            } catch {
                return (.failure(Self.explanation(of: error, for: machine)), nil)
            }
        case .control:
            guard let call = request.control, !call.steps.isEmpty else { return (.failure("Missing what to do on the machine's desktop."), nil) }
            guard machine.configuration.automation.isAllowed else {
                return (.failure(Self.explanation(of: GuestJobError.notAllowed(name: machine.name), for: machine)), nil)
            }
            guard !machine.agent.isLocked else {
                return (.failure(Self.explanation(of: GuestJobError.locked(name: machine.name), for: machine)), nil)
            }
            guard machine.state == .running else { return (.failure(VMError.notRunning(name: machine.name).localizedDescription), nil) }
            return (success(machine), { connection in await self.serveControl(call, of: machine, connection: connection) })
        default:
            return (.failure("This command doesn't open a stream."), nil)
        }
    }

    /// How long a guest's agent gets to end a job that was called off, before the app closes the line.
    private static let jobCallOffPatience: TimeInterval = 15

    /// Does what `swiftvm control` asked, and sends how it went as frames, the way a job's output comes.
    private func serveControl(_ call: ControlCall, of machine: VirtualMachine, connection: Int32) async {
        let controller = controller(of: machine)
        let work = Task { await controller.perform(call) }
        // The tool says nothing after its request, so that what shows on the connection is that it has
        // gone. What it asked for is called off then: a wait of ten minutes has nobody to wait for.
        let watch = ControlHangUp.watch(connection) { work.cancel() }
        let outcome = await work.value
        watch.cancel()
        let data = ControlOutcomeCoding.data(for: outcome)
        // Writing waits for the tool to read, and holds a thread of its own for that.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                if JobFrame.write(.output, data, to: connection) {
                    JobFrame.write(.end, JobFrame.end(.success).payload, to: connection)
                }
                // The tool hangs up once it has read how it ended. Closing before that could take the
                // end with it. The connection itself is closed by whoever handed it over.
                shutdown(connection, SHUT_WR)
                var waiting = pollfd(fd: connection, events: Int16(POLLIN), revents: 0)
                var rest = [UInt8](repeating: 0, count: 4096)
                let deadline = Date().addingTimeInterval(5)
                while deadline.timeIntervalSinceNow > 0 {
                    let ready = poll(&waiting, 1, Int32(max(deadline.timeIntervalSinceNow, 0) * 1000))
                    if ready < 0, errno == EINTR { continue }
                    guard ready > 0, read(connection, &rest, rest.count) > 0 else { break }
                }
                continuation.resume()
            }
        }
    }

    /// Why a job wasn't started, with what whoever is at the terminal can do about it.
    static func explanation(of error: any Error, for machine: VirtualMachine) -> String {
        let alias = machine.configuration.ssh.alias
        let name = alias.isEmpty ? machine.id.uuidString : alias
        let advice: String? = switch error as? GuestJobError {
        case .notAllowed: "Turn it on in the machine's settings, or with `swiftvm automation \(name) on`."
        case .locked: "Only someone who administers the guest can unlock it, with its password: in the machine's settings, or with `swiftvm lock \(name) off --password <password>`."
        case .noAgent: "`swiftvm wait \(name)` waits for them, and `swiftvm install-tools \(name)` installs them."
        case .notOffered: "Update them with `swiftvm install-tools \(name)`."
        case .noAnswer, .tooLong, .refused, nil: nil
        }
        return [error.localizedDescription, advice].compactMap { $0 }.joined(separator: " ")
    }

    /// Connects a `swiftvm console` session to a machine's serial console and returns when the tool hangs
    /// up. Like a cable, the session survives the machine being stopped and started.
    private nonisolated static func serveConsole(_ console: SerialConsole, name: String, connection: Int32) async {
        let writer = ConsoleClientWriter(descriptor: connection)
        let token = console.addListener { event in
            switch event {
            case .output(let data):
                writer.write(data)
            case .connectionChanged(let isConnected):
                writer.write(Data("\r\n[“\(name)” \(isConnected ? "is starting" : "has stopped")]\r\n".utf8))
            }
        }
        if !console.isConnected {
            writer.write(Data("[“\(name)” isn't running. The console comes to life when it starts.]\r\n".utf8))
        }

        // What is typed goes to the guest. This holds a thread, not the main actor, until the tool leaves.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = read(connection, &buffer, buffer.count)
                    if count > 0 {
                        console.send(Data(buffer[0..<count]))
                    } else if count == 0 || errno != EINTR {
                        break
                    }
                }
                continuation.resume()
            }
        }
        console.removeListener(token)
        // The connection is closed after this returns; nothing may be written to its number any more.
        writer.close()
    }
}

/// Writes console output to one `swiftvm console` session without ever holding up the guest: the writes
/// queue up behind a slow terminal instead. A terminal that has stopped taking output altogether (a
/// tool that was stopped or sent to the background) is cut off once too much has piled up.
/// The lock protects the backlog and finish flag, and the serial queue orders writes before close.
private nonisolated final class ConsoleClientWriter: @unchecked Sendable {
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "SwiftVM console session")
    private let lock = NSLock()
    /// Bytes handed to ``write(_:)`` that haven't reached the terminal yet.
    private var backlog = 0
    /// Set when nothing more may be done with the descriptor, either way.
    private var isFinished = false

    static let backlogLimit = 4 << 20

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    func write(_ data: Data) {
        let isAccepted = lock.withLock {
            guard !isFinished else { return false }
            backlog += data.count
            if backlog > Self.backlogLimit {
                isFinished = true
                // Ends the read that waits for the terminal's typing, and with it the session.
                shutdown(descriptor, SHUT_RDWR)
                return false
            }
            return true
        }
        guard isAccepted else { return }
        queue.async { [self] in
            defer { lock.withLock { backlog -= data.count } }
            data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    guard !lock.withLock({ isFinished }) else { return }
                    let written = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                    if written > 0 {
                        offset += written
                    } else if errno != EINTR {
                        return
                    }
                }
            }
        }
    }

    /// Returns once nothing more will be written, so that the descriptor can be closed.
    func close() {
        lock.withLock { isFinished = true }
        queue.sync {}
    }
}
