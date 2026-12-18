import Foundation
import GuestChannel
import SwiftVMProtocol
import Testing
@testable import VMCore

@MainActor
@Suite struct SingleShutdownTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-shutdown-\(UUID().uuidString)")
    private let provider = FakeProvider()
    private var backend: FakeBackend { provider.backend }

    private func machine() async throws -> VirtualMachine {
        let configuration = VMConfiguration(name: "Test", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 2 << 30, disks: [])
        let bundle = try VMBundle.create(at: directory.appending(path: "Test.swiftvm"), configuration: configuration)
        let machine = try VirtualMachine(bundle: bundle)
        machine.backendProvider = provider
        machine.isHostLocked = { false }
        machine.shutdownRequestRepeatInterval = .milliseconds(5)
        machine.shutdownRequestTimeout = .milliseconds(15)
        await machine.start()
        try #require(machine.state == .running)
        return machine
    }

    @Test func aPowerButtonTimeoutNeverRepeatsOrForcesAndALaterCallIsANewAttempt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await machine()
        machine.lastError = VMErrorInfo(title: "Keep", message: "Existing evidence")
        let result = await machine.shutDownOnce(using: .powerButton, timeout: .milliseconds(50))
        #expect(result == SingleShutdownResult(delivery: .unknown, state: .running, timedOut: true))
        #expect(backend.stopRequests == 1)
        #expect(backend.forceStops == 0)
        #expect(machine.lastError?.message == "Existing evidence")
        try await Task.sleep(for: .milliseconds(40))
        #expect(backend.stopRequests == 1)
        _ = await machine.shutDownOnce(using: .powerButton, timeout: .milliseconds(10))
        #expect(backend.stopRequests == 2)
        #expect(backend.forceStops == 0)
    }

    @Test func aFailedButtonRequestDoesNotFallBackOrForce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await machine()
        backend.requestError = POSIXError(.EIO)
        let result = await machine.shutDownOnce(using: .powerButton, timeout: .milliseconds(10))
        #expect(result.delivery == .unknown)
        #expect(result.state == .running)
        #expect(result.requestError != nil)
        #expect(backend.stopRequests == 1)
        #expect(backend.forceStops == 0)
    }

    @Test func unsupportedAndAlreadyStoppedMachinesGetNoRequest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await machine()
        backend.canRequestStop = false
        #expect(await machine.shutDownOnce(using: .powerButton).delivery == .unsupported)
        #expect(await machine.shutDownOnce(using: .agent).delivery == .unsupported)
        #expect(machine.state == .running)
        backend.eventHandler?(.guestDidStop)
        #expect(await machine.shutDownOnce(using: .powerButton).delivery == .alreadyStopped)
        #expect(backend.stopRequests == 0)
        #expect(backend.forceStops == 0)
    }

    @Test func observationEndsWhenTheBackendReportsStopped() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await machine()
        let request = Task { await machine.shutDownOnce(using: .powerButton, timeout: .seconds(5)) }
        let deadline = ContinuousClock.now + .seconds(2)
        while backend.stopRequests == 0, ContinuousClock.now < deadline { await Task.yield() }
        try #require(backend.stopRequests == 1)
        backend.eventHandler?(.guestDidStop)
        let result = await request.value
        #expect(ContinuousClock.now < deadline)
        #expect(result == SingleShutdownResult(delivery: .unknown, state: .stopped))
        #expect(backend.stopRequests == 1)
        #expect(backend.forceStops == 0)
    }

    @Test func callerCancellationDoesNotRepeatOrForceTheRequest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await machine()
        let request = Task { await machine.shutDownOnce(using: .powerButton, timeout: .seconds(5)) }
        let deadline = ContinuousClock.now + .seconds(2)
        while backend.stopRequests == 0, ContinuousClock.now < deadline { await Task.yield() }
        try #require(backend.stopRequests == 1)
        request.cancel()
        let result = await request.value
        #expect(!result.timedOut)
        #expect(result.state == .running)
        #expect(backend.stopRequests == 1)
        #expect(backend.forceStops == 0)
    }

    enum Answer: Sendable, CaseIterable { case accepted, rejected, silent, disconnected, cancelled, automationDisabled }

    @Test(arguments: Answer.allCases)
    func anAgentAnswerNeverTriggersAFallback(answer: Answer) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try await machine()
        machine.agent.stop()
        var descriptors: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let app = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        let far = peer.fileDescriptor
        _ = fcntl(far, F_SETNOSIGPIPE, 1)
        defer { machine.agent.stop(); try? peer.close() }
        _ = ByteRelay.writeAll(ArraySlice(GuestMessageCoding.line(for: AgentMessage.hello(AgentHello(agent: "1.8")))), to: far)
        var didConnect = false
        machine.agent.start {
            guard !didConnect else { throw POSIXError(.ECONNREFUSED) }
            didConnect = true
            return app
        }
        try #require(await machine.agent.waitUntilConnected(timeout: .seconds(5)))
        if answer == .automationDisabled {
            try machine.updateConfiguration { $0.automation.isAllowed = false }
        }
        // A slow rejection still counts if it arrives before the caller's deadline.
        if answer == .rejected { machine.agent.requestTimeout = .milliseconds(10) }
        let request = Task { await machine.shutDownOnce(using: .agent, timeout: .seconds(2)) }
        // Keep listening until after the observation has ended, including retries at timeout.
        let counts = AsyncStream.makeStream(of: Int.self)
        Thread.detachNewThread {
            var count = 0
            defer {
                counts.continuation.yield(count)
                counts.continuation.finish()
            }
            while let line = GuestJobLine.read(from: far, timeout: 5) {
                guard case .shutDown(let id) = GuestMessageCoding.message(HostMessage.self, from: line) else { continue }
                count += 1
                switch answer {
                case .accepted, .rejected:
                    if answer == .rejected {
                        // Check for a retry past the ordinary timeout before the agent says no.
                        let until = Date().addingTimeInterval(0.1)
                        while let next = GuestJobLine.read(from: far, timeout: until.timeIntervalSinceNow) {
                            if case .shutDown = GuestMessageCoding.message(HostMessage.self, from: next) { count += 1 }
                        }
                    }
                    let result = GuestRequestResult(id: id, ok: answer == .accepted, error: answer == .rejected ? "no\n\u{1B}" : nil)
                    _ = ByteRelay.writeAll(ArraySlice(GuestMessageCoding.line(for: AgentMessage.result(result))), to: far)
                case .silent, .automationDisabled: break
                case .cancelled: request.cancel()
                case .disconnected:
                    shutdown(far, SHUT_RDWR)
                    return
                }
            }
        }
        let result = await request.value
        if answer == .cancelled { #expect(machine.agent.isConnected) }
        try await Task.sleep(for: .milliseconds(40))
        machine.agent.stop()
        var iterator = counts.stream.makeAsyncIterator()
        let count = await iterator.next()
        let expected: SingleShutdownResult.Delivery = switch answer {
        case .accepted: .accepted
        case .rejected: .rejected
        case .silent, .disconnected, .cancelled: .unknown
        case .automationDisabled: .unsupported
        }
        #expect(result.delivery == expected)
        #expect(result.state == .running)
        #expect(result.timedOut == [Answer.accepted, .silent, .disconnected].contains(answer))
        if answer == .rejected { #expect(result.requestError == "no") }
        #expect(count == (answer == .automationDisabled ? 0 : 1))
        #expect(backend.stopRequests == 0)
        #expect(backend.forceStops == 0)
    }
}
