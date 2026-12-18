import Foundation
import SwiftVMProtocol
import Testing
@testable import VMControl

@Suite struct VMControlTests {
    @Test func aToolThatHasGoneIsNoticed() throws {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        defer { close(ends[0]) }
        let told = DispatchSemaphore(value: 0)
        let watch = ControlHangUp.watch(ends[0]) { told.signal() }
        defer { watch.cancel() }
        #expect(told.wait(timeout: .now() + .milliseconds(100)) == .timedOut)
        close(ends[1])
        #expect(told.wait(timeout: .now() + 5) == .success)
    }

    @Test func failedHangUpRegistrationDoesNotSubmitShutdown() async {
        await #expect(throws: ControlSocketError.self) {
            try await ControlServer.observeShutdown(ControlRequest(command: .shutdownOnce), on: Int32.max) { _ in
                Issue.record("Shutdown was submitted before the watcher was ready.")
                return ControlResponse(ok: true)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func disconnectCancelsShutdownEvenWithAnotherRequestQueued(queuedRequest: Bool) async throws {
        var ends: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        let (server, client) = (ends[0], ends[1])
        defer { close(server); close(client) }
        if queuedRequest {
            var byte = UInt8(ascii: "{")
            try #require(send(client, &byte, 1, MSG_DONTWAIT) == 1)
        }
        let request = ControlRequest(command: .shutdownOnce, machine: "fixture", shutdownMechanism: "power-button")
        let response = try await ControlServer.observeShutdown(request, on: server) { _ in
            // Queued data alone must not end the wait, nor be consumed by the watcher.
            if queuedRequest {
                try? await Task.sleep(for: .milliseconds(100))
                #expect(!Task.isCancelled)
                var byte: UInt8 = 0
                #expect(recv(server, &byte, 1, MSG_DONTWAIT | MSG_PEEK) == 1)
                #expect(byte == UInt8(ascii: "{"))
            }
            #expect(shutdown(client, SHUT_RDWR) == 0)
            do {
                try await Task.sleep(for: .seconds(5))
                return .failure("The client left without cancelling the observation.")
            } catch {
                return ControlResponse(ok: Task.isCancelled)
            }
        }
        #expect(response.ok)
    }

    @Test func aColonNamesAPlaceInAGuest() {
        #expect(CopyEndpoint("web:/etc/hosts") == .guest(machine: "web", path: "/etc/hosts"))
        #expect(CopyEndpoint("Web Server:notes.txt") == .guest(machine: "Web Server", path: "notes.txt"))
        #expect(CopyEndpoint("web:") == .guest(machine: "web", path: ""))
        // Only the first colon counts: what follows is the path, colons and all.
        #expect(CopyEndpoint("web:/tmp/a:b") == .guest(machine: "web", path: "/tmp/a:b"))
        #expect(CopyEndpoint("notes.txt") == .local("notes.txt"))
        #expect(CopyEndpoint("/Users/me/notes.txt") == .local("/Users/me/notes.txt"))
        // A slash before the colon makes it a file here whose name has a colon in it.
        #expect(CopyEndpoint("./notes:old.txt") == .local("./notes:old.txt"))
        #expect(CopyEndpoint(":odd") == .local(":odd"))
    }
}
