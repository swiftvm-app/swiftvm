import Foundation
import GuestChannel
import SwiftVMProtocol
import VMControl

enum Stop {
    struct ParseError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(_ command: String, _ arguments: [String]) {
        do {
            let request = try parse(command, arguments)
            guard let mechanism = request.shutdownMechanism else {
                printTable(send(request).machines)
                return
            }
            let result = try outcome(from: sendOnce(request))
            print("Shutdown request (\(mechanism)): \(result.delivery)")
            print("Observed state: \(result.observedState)")
            print("Observation timed out: \(result.timedOut ? "yes" : "no")")
            if let error = result.requestError { print("Request error: \(error)") }
            exit(status(for: result))
        } catch let error as NoReply {
            fail(error.localizedDescription, status: 124)
        } catch {
            fail(error.localizedDescription)
        }
    }

    // Even an app diagnostic can contain a machine name with line breaks or terminal controls.
    static func outcome(from response: ControlResponse) throws -> ControlResponse.Shutdown {
        guard response.ok else {
            throw ParseError(message: ShownText.line(response.error ?? "The shutdown request failed.", limit: 500))
        }
        guard var result = response.shutdown else {
            throw ParseError(message: "The app didn't return the shutdown outcome.")
        }
        result.requestError = result.requestError.map { ShownText.line($0, limit: 500) }
        return result
    }

    // Older tools ignore extra arguments to `stop`, so a request that must not escalate needs
    // its own command on the command line as well as on the control socket.
    static func parse(_ command: String, _ arguments: [String]) throws -> ControlRequest {
        if command == "stop" {
            guard arguments.count == 1 else { throw ParseError(message: "Usage: swiftvm stop <machine>") }
            return ControlRequest(command: .stop, machine: arguments[0])
        }
        let usage = ParseError(message: "Usage: swiftvm shutdown-once <machine> --via agent|power-button [--timeout <seconds>]")
        var options = arguments.makeIterator()
        guard command == "shutdown-once", let machine = options.next(),
              !machine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw usage }
        var mechanism: String?
        var timeout: Double?
        while let option = options.next() {
            guard let value = options.next() else { throw usage }
            switch option {
            case "--via" where mechanism == nil:
                guard value == "agent" || value == "power-button" else { throw usage }
                mechanism = value
            case "--timeout" where timeout == nil:
                guard let seconds = Double(value), ControlRequest.isValidShutdownTimeout(seconds) else {
                    throw ParseError(message: "--timeout needs seconds greater than zero and at most 86400.")
                }
                timeout = seconds
            default:
                throw usage
            }
        }
        guard let mechanism else { throw usage }
        return ControlRequest(command: .shutdownOnce, machine: machine, timeout: timeout, shutdownMechanism: mechanism)
    }

    struct NoReply: LocalizedError {
        var errorDescription: String? { "The app didn't answer in time. Shutdown delivery and machine state are unknown." }
    }

    static func sendOnce(_ request: ControlRequest, client: ControlClient? = nil) throws -> ControlResponse {
        let deadline = DispatchTime.now() + (request.timeout ?? ControlRequest.defaultShutdownTimeout)
        let client = client ?? .commandLine(until: deadline)
        let connection: Int32
        do {
            connection = try client.connect()
        } catch where DispatchTime.now() >= deadline {
            throw NoReply()
        }
        _ = fcntl(connection, F_SETNOSIGPIPE, 1)
        // Allow the app to report the final state at the deadline, but don't wait indefinitely for
        // a silent peer. Only the timer closes the descriptor, so it can't interrupt a later socket.
        let cutoff = deadline + .milliseconds(250)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global())
        timer.setEventHandler { shutdown(connection, SHUT_RDWR) }
        timer.setCancelHandler { close(connection) }
        timer.schedule(deadline: cutoff)
        timer.activate()
        defer { timer.cancel() }
        guard DispatchTime.now() < deadline else { throw NoReply() }
        do {
            return try client.exchange(request, over: connection)
        } catch {
            if DispatchTime.now() >= cutoff { throw NoReply() }
            throw error
        }
    }

    static func status(for result: ControlResponse.Shutdown) -> Int32 {
        if result.observedState == "stopped" { return 0 }
        return result.timedOut ? 124 : 1
    }
}
