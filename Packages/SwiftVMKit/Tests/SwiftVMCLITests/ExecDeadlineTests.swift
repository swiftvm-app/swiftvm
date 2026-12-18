import Darwin
import Foundation
import GuestChannel
import SwiftVMProtocol
import Testing
@testable import SwiftVMCLI

@Suite struct ExecDeadlineTests {
    // The CLI can block in a socket or a full pipe. Give it its own thread and bound the child even
    // if the deadline never fires.
    private static func run(_ operation: @escaping @Sendable () throws -> Never) async throws {
        alarm(6)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            Thread.detachNewThread {
                do { try operation() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    @Test func anExpiredRequestIsNotSentWhileReportingIsBlocked() async {
        await #expect(processExitsWith: .exitCode(124)) {
            try await Self.run {
                let pipe = try Self.fullPipe()
                try #require(dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == STDOUT_FILENO)
                try withExtendedLifetime(pipe) { try Self.exec(.expired) }
            }
        }
    }

    @Test func execTimesOutBeforeTheAppAcceptsTheJob() async throws {
        let result = try await #require(processExitsWith: .exitCode(124), observing: [\.standardOutputContent]) {
            try await Self.run { try Self.exec(.unanswered) }
        }
        let record = try Self.timeoutRecord(in: result)
        #expect(record["machineID"] == nil)
    }

    @Test func setupAndExecutionShareOneDeadlineAndReportTheResolvedMachine() async throws {
        let result = try await #require(processExitsWith: .exitCode(124), observing: [\.standardOutputContent, \.standardErrorContent]) {
            try await Self.run { try Self.exec(.delayed) }
        }
        let record = try Self.timeoutRecord(in: result)
        #expect(record["machineID"] as? String == Self.machineID.uuidString)
        #expect(String(decoding: result.standardErrorContent, as: UTF8.self).contains("guest completion is unknown"))
    }

    private static func timeoutRecord(in result: ExitTest.Result) throws -> [String: Any] {
        let bytes = result.standardOutputContent
        try #require(bytes.last == UInt8(ascii: "\n"))
        let record = try #require(JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any])
        #expect(record["completion"] as? String == "unknown")
        #expect(record["status"] == nil)
        #expect(record["signal"] == nil)
        return record
    }

    private static let machineID = UUID(uuidString: "7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11")!

    private enum Handshake: String {
        case expired = "0.000000001"
        case unanswered = "0.3"
        case delayed = "2"
    }

    private static func exec(_ handshake: Handshake) throws -> Never {
        // A long temporary directory can exceed the Unix socket path limit.
        let home = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try #require(setenv(ControlPaths.homeEnvironmentKey, home.path, 1) == 0)
        let listener = try ControlSocket.listen(at: ControlPaths.socket)
        Thread.detachNewThread {
            let connection = accept(listener, nil, nil)
            close(listener)
            // The socket stays connected, and the child exits without running defers.
            do { try FileManager.default.removeItem(at: home) } catch { _exit(98) }
            guard connection >= 0 else { _exit(98) }
            let request = ControlSocket.readLine(from: connection)
            if handshake == .expired {
                // The deadline has already passed by the time connect returns.
                if request != nil { _exit(97) }
                return
            }
            guard request != nil else { _exit(98) }
            guard handshake == .delayed else { return }
            // Each stage fits in two seconds, but together they don't. With a long enough deadline
            // macOS can also deliver two ordinary timers 50 ms apart in the same wake-up.
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                let machine = MachineSummary(id: machineID, name: "fixture", state: "running", system: "Linux", address: nil,
                                             sshAlias: nil, cpuCount: 2, memorySize: 1, diskAllocated: 0, diskCapacity: 1)
                do {
                    try ControlSocket.writeLine(JSONEncoder().encode(ControlResponse(ok: true, machines: [machine])), to: connection)
                } catch { _exit(98) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
                    JobFrame.write(.end, JobFrame.end(.success).payload, to: connection)
                }
            }
        }
        let receipt = dup(STDOUT_FILENO)
        try #require(receipt > STDERR_FILENO)
        GuestJobs.exec(["fixture", "--timeout", handshake.rawValue, "--result-fd", String(receipt), "--", "true"])
    }

    @Test func aRejectedJobReleasesTheConnectionBeforeReporting() async {
        await #expect(processExitsWith: .exitCode(125)) {
            try await Self.run {
                var ends: [Int32] = [-1, -1]
                try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
                let peer = ends[1]
                let pipe = try Self.fullPipe()
                let writer = try ExecCompletionWriter(descriptor: pipe.fileHandleForWriting.fileDescriptor)
                writer.connected(to: ends[0])
                Thread.detachNewThread {
                    // Only let the record through once the app knows not to wait for another request.
                    guard ControlSocket.readLine(from: peer) == nil else { _exit(98) }
                    _ = pipe.fileHandleForReading.availableData
                }
                withExtendedLifetime(pipe) {
                    writer.finish(ExecCompletion(machine: "fixture", machineID: nil, end: nil), status: 125, diagnostic: "Automation is off.")
                }
            }
        }
    }

    @Test func aFailedRecordDoesNotHideTheOriginalDiagnostic() async throws {
        let result = try await #require(processExitsWith: .exitCode(125), observing: [\.standardErrorContent]) {
            try await Self.run {
                var ends: [Int32] = [-1, -1]
                try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
                try #require(shutdown(ends[0], SHUT_WR) == 0)
                let writer = try ExecCompletionWriter(descriptor: ends[0])
                writer.finish(ExecCompletion(machine: "fixture", machineID: nil, end: nil), status: 125, diagnostic: "Automation is off.")
            }
        }
        let errors = String(decoding: result.standardErrorContent, as: UTF8.self)
        #expect(errors.contains("Automation is off."))
        #expect(errors.contains("Couldn't write the exec completion record."))
    }

    private static func fullPipe() throws -> Pipe {
        let pipe = Pipe()
        let descriptor = pipe.fileHandleForWriting.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        try #require(flags >= 0)
        try #require(fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0)
        let bytes = [UInt8](repeating: 0x78, count: 512)
        while true {
            let count = Darwin.write(descriptor, bytes, bytes.count)
            if count > 0 || (count < 0 && errno == EINTR) { continue }
            try #require(count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            try #require(fcntl(descriptor, F_SETFL, flags) == 0)
            return pipe
        }
    }

    @Test func aBlockedRecordCannotReportGuestSuccess() async {
        await #expect(processExitsWith: .exitCode(125)) {
            try await Self.run {
                let pipe = try Self.fullPipe()
                let writer = try ExecCompletionWriter(descriptor: pipe.fileHandleForWriting.fileDescriptor)
                writer.armDeadline(0.2, machine: "fixture")
                withExtendedLifetime(pipe) {
                    writer.finish(ExecCompletion(machine: "fixture", machineID: nil, end: .success), status: 0)
                }
            }
        }
    }

    @Test func aBlockedDiagnosticDoesNotTurnKnownCompletionIntoTimeout() async {
        await #expect(processExitsWith: .exitCode(7)) {
            try await Self.run {
                let pipe = try Self.fullPipe()
                try #require(dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO) == STDERR_FILENO)
                let writer = try ExecCompletionWriter(descriptor: nil)
                writer.armDeadline(0.2, machine: "fixture")
                withExtendedLifetime(pipe) {
                    writer.finish(ExecCompletion(machine: "fixture", machineID: nil, end: JobEnd(status: 7)), status: 7, diagnostic: "known completion")
                }
            }
        }
    }

    @Test func aBlockedTimeoutDiagnosticDoesNotLoseTheRecord() async throws {
        let result = try await #require(processExitsWith: .exitCode(124), observing: [\.standardOutputContent]) {
            try await Self.run {
                let pipe = try Self.fullPipe()
                try #require(dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO) == STDERR_FILENO)
                try withExtendedLifetime(pipe) { try Self.exec(.unanswered) }
            }
        }
        _ = try Self.timeoutRecord(in: result)
    }
}
