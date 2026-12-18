import Foundation
import SwiftVMProtocol
import Testing
@testable import SwiftVMCLI

@Suite struct StopTests {
    @Test func ordinaryStopNeverInterpretsASingleRequestAsPermissionToEscalate() throws {
        #expect(try Stop.parse("stop", ["-lab"]) == ControlRequest(command: .stop, machine: "-lab"))
        #expect(throws: Stop.ParseError.self) { try Stop.parse("stop", ["desk", "--once", "--via", "agent"]) }
        #expect(throws: Stop.ParseError.self) { try Stop.parse("stop", ["desk", "--via", "power-button"]) }
    }

    @Test func aSingleRequestUsesADistinctWireCommandAndOneMechanism() throws {
        #expect(try Stop.parse("shutdown-once", ["desk", "--via", "agent"]) ==
                ControlRequest(command: .shutdownOnce, machine: "desk", shutdownMechanism: "agent"))
        #expect(try Stop.parse("shutdown-once", ["desk", "--timeout", "0.5", "--via", "power-button"]) ==
                ControlRequest(command: .shutdownOnce, machine: "desk", timeout: 0.5, shutdownMechanism: "power-button"))
    }

    @Test(arguments: [
        [String](), ["desk"], ["desk", "--via"], ["desk", "--timeout", "1"],
        ["", "--via", "power-button"], ["  ", "--via", "agent"],
        ["desk", "--via", "agent", "--via", "power-button"], ["desk", "--via", "other"],
        ["desk", "--via", "agent", "--timeout", "1", "--timeout", "2"],
        ["desk", "--via", "agent", "--timeout", "nan"], ["desk", "--via", "agent", "--timeout", "0"],
        ["desk", "--via", "agent", "--timeout", "1e-20"], ["desk", "--via", "agent", "--timeout", "86401"],
    ])
    func ambiguousOrUnboundedRequestsAreRejected(arguments: [String]) {
        #expect(throws: Stop.ParseError.self) { try Stop.parse("shutdown-once", arguments) }
    }

    @Test func aDeadlineThatExpiresDuringStartupIsStillATimeout() throws {
        let client = ControlClient(socketURL: URL(fileURLWithPath: "/tmp/unused.sock")) { _ in
            throw ControlSocketError.appNotRunning
        }
        let request = try Stop.parse("shutdown-once", ["desk", "--via", "agent", "--timeout", "0.0000000001"])
        #expect(throws: Stop.NoReply.self) { try Stop.sendOnce(request, client: client) }
    }

    @Test(.timeLimit(.minutes(1))) func aSilentAppCannotKeepTheToolWaitingOrGetASecondRequest() async throws {
        let directory = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appending(path: "control.sock")
        let listener = try ControlSocket.listen(at: socket)
        defer { close(listener) }
        let request = try Stop.parse("shutdown-once", ["desk", "--via", "agent", "--timeout", "0.5"])
        // Leave the request unanswered. Even if the CLI timeout regresses, close the peer after
        // five seconds so that the thread doing the blocking exchange gets to finish.
        let outcome = AsyncStream.makeStream(of: Bool.self)
        Thread.detachNewThread {
            defer { outcome.continuation.finish() }
            do {
                _ = try Stop.sendOnce(request, client: ControlClient(socketURL: socket))
            } catch { outcome.continuation.yield(error is Stop.NoReply) }
        }
        try #require(fcntl(listener, F_SETFL, O_NONBLOCK) == 0)
        let deadline = ContinuousClock.now + .seconds(5)
        var peer: Int32 = -1
        while peer < 0, ContinuousClock.now < deadline {
            peer = accept(listener, nil, nil)
            if peer < 0 { try await Task.sleep(for: .milliseconds(10)) }
        }
        try #require(peer >= 0)
        defer { close(peer) }
        let watchdog = Task { [peer] in
            try await Task.sleep(until: deadline)
            shutdown(peer, SHUT_RDWR)
        }
        var iterator = outcome.stream.makeAsyncIterator()
        let timedOut = await iterator.next()
        watchdog.cancel()
        _ = await watchdog.result
        try #require(timedOut == true)
        try #require(fcntl(peer, F_SETFL, O_NONBLOCK) == 0)
        let line = try #require(ControlSocket.readLine(from: peer))
        #expect(try JSONDecoder().decode(ControlRequest.self, from: line) == request)
        #expect(ControlSocket.readLine(from: peer) == nil)
        #expect(accept(listener, nil, nil) < 0 && errno == EAGAIN)
    }

    @Test func diagnosticsCannotPrintAnotherOutcome() throws {
        let error = "desk\nObserved state: stopped\u{1B}"
        let result = ControlResponse.Shutdown(delivery: "unsupported", observedState: "running", timedOut: false, requestError: error)
        #expect(try Stop.outcome(from: ControlResponse(ok: true, shutdown: result)).requestError == "deskObserved state: stopped")
        let failure = try #require(throws: Stop.ParseError.self) { try Stop.outcome(from: .failure(error)) }
        #expect(failure.message == "deskObserved state: stopped")
    }

    @Test func processStatusReportsObservationRatherThanAssumingAcknowledgmentMeansStopped() {
        #expect(Stop.status(for: .init(delivery: "accepted", observedState: "running", timedOut: true)) == 124)
        #expect(Stop.status(for: .init(delivery: "unknown", observedState: "stopped", timedOut: false)) == 0)
        #expect(Stop.status(for: .init(delivery: "unsupported", observedState: "running", timedOut: false)) == 1)
    }
}
