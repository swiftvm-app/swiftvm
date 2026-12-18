import Foundation
import GuestChannel
import Synchronization
import SwiftVMProtocol

/// Separate from the guest's byte streams and the CLI's exit status, which can have the same values.
struct ExecCompletion: Encodable {
    enum Completion: String, Encodable {
        case exited, signaled, unknown
    }

    let schemaVersion = 1
    let machine: String
    let machineID: UUID?
    let completion: Completion
    let status: Int32?
    let signal: Int32?

    init(machine: String, machineID: UUID?, end: JobEnd?) {
        self.machine = machine
        self.machineID = machineID
        // An error or an ambiguous/malformed end is not evidence of guest completion.
        if let end, end.error == nil, let status = end.status, end.signal == nil {
            completion = .exited
            self.status = status
            signal = nil
        } else if let end, end.error == nil, end.status == nil, let signal = end.signal, (1...127).contains(signal) {
            completion = .signaled
            status = nil
            self.signal = signal
        } else {
            completion = .unknown
            status = nil
            signal = nil
        }
    }
}

/// Owns a duplicate so the receipt never accidentally uses a subsequently opened job connection.
final class ExecCompletionWriter: Sendable {
    struct InvalidDescriptor: Error, LocalizedError {
        var errorDescription: String? { "--result-fd needs an open, writable descriptor greater than 2." }
    }

    private struct State {
        var deadline: DispatchTime?
        var machineID: UUID?
        var connection: Int32?
        var jobAccepted = false
        // Only one reporter can claim the result. Its status is what to exit with if reporting blocks.
        var exitStatus: Int32?
    }

    private let descriptor: Int32?
    private let state = Mutex(State())

    init(descriptor: Int32?) throws {
        guard let descriptor else {
            self.descriptor = nil
            return
        }
        guard descriptor > STDERR_FILENO else { throw InvalidDescriptor() }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, flags & O_ACCMODE != O_RDONLY else { throw InvalidDescriptor() }
        let owned = fcntl(descriptor, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
        guard owned >= 0 else { throw InvalidDescriptor() }
        self.descriptor = owned
        _ = fcntl(owned, F_SETNOSIGPIPE, 1)
    }

    deinit {
        if let descriptor { close(descriptor) }
    }

    /// A caller must read a whole line before trusting it; a failed write can leave a partial record.
    func write(_ completion: ExecCompletion) throws {
        guard let descriptor else { return }
        try ControlSocket.writeLine(JSONEncoder().encode(completion), to: descriptor)
    }

    /// The app can stop answering before it accepts the job, and the caller can stop reading at any time.
    func armDeadline(_ seconds: Double, machine: String) {
        let deadline = DispatchTime.now() + seconds
        state.withLock { $0.deadline = deadline }
        Self.schedule(at: deadline) {
            let timeout = self.state.withLock { state -> ExecCompletion? in
                guard state.exitStatus == nil else { return nil }
                state.exitStatus = GuestJobs.timedOutStatus
                return ExecCompletion(machine: machine, machineID: state.machineID, end: nil)
            }
            // Two ordinary timers armed together can fire in the same wake-up, losing the record.
            // Arm the cutoff only once we know the outcome, before doing any potentially blocking I/O.
            Self.schedule(at: deadline + .milliseconds(50)) {
                let status = self.state.withLock { $0.exitStatus! }
                // Flushing stdio can itself wait for a reader.
                _exit(status)
            }
            if let timeout {
                self.publish(timeout, status: GuestJobs.timedOutStatus,
                             diagnostic: "The command didn't finish in \(seconds.formatted()) seconds; guest completion is unknown.")
            }
        }
    }

    private static func schedule(at deadline: DispatchTime, action: @escaping @Sendable () -> Void) {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global())
        timer.setEventHandler {
            timer.cancel()
            action()
        }
        timer.schedule(deadline: deadline)
        timer.activate()
    }

    func connected(to connection: Int32) {
        // If connecting took the whole allowance, don't send a command while the timeout is reported.
        guard updateIfRunning({ $0.connection = connection }) else {
            close(connection)
            waitForTimeout()
        }
    }

    func accepted(by machineID: UUID?) {
        guard updateIfRunning({ state in
            state.jobAccepted = true
            state.machineID = machineID
        }) else { waitForTimeout() }
    }

    func finish(_ completion: ExecCompletion, status: Int32, diagnostic: String? = nil) -> Never {
        var rejected: Int32?
        let won = updateIfRunning { state in
            // A guest success is not a successful invocation until its requested record is complete.
            state.exitStatus = descriptor == nil ? status : GuestJobs.failedStatus
            if !state.jobAccepted { swap(&rejected, &state.connection) }
        }
        guard won else { waitForTimeout() }
        // The host waits for another request after a rejection. Close our end before a full
        // result pipe can block us. Once accepted, the input thread can still use the descriptor.
        if let rejected { close(rejected) }
        publish(completion, status: status, diagnostic: diagnostic)
    }

    private func updateIfRunning(_ update: (inout State) -> Void) -> Bool {
        state.withLock { state in
            guard state.exitStatus == nil else { return false }
            if let deadline = state.deadline, DispatchTime.now() >= deadline { return false }
            update(&state)
            return true
        }
    }

    private func waitForTimeout() -> Never {
        // The deadline owns the report and will exit the process.
        while true { pause() }
    }

    private func publish(_ completion: ExecCompletion, status: Int32, diagnostic: @autoclosure () -> String?) -> Never {
        func diagnose() {
            if let message = diagnostic() {
                FileHandle.standardError.write(Data("swiftvm: \(message)\n".utf8))
            }
        }
        // A timeout can interrupt the exchange itself. Shut down the socket without freeing
        // a descriptor another thread may still use.
        let (connection, timed) = state.withLock { ($0.connection, $0.deadline != nil) }
        if let connection { shutdown(connection, SHUT_RDWR) }
        // Keep the usual diagnostic first unless a blocked stderr could cost us the completion record.
        if !timed { diagnose() }
        let failure: String?
        do {
            try write(completion)
            failure = nil
        } catch {
            failure = "Couldn't write the exec completion record."
        }
        state.withLock { $0.exitStatus = failure == nil ? status : GuestJobs.failedStatus }
        if timed { diagnose() }
        if let failure { fail(failure, status: GuestJobs.failedStatus) }
        exit(status)
    }
}
