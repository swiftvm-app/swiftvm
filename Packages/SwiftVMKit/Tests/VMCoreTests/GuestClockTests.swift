import Foundation
import GuestChannel
import SwiftVMProtocol
import Testing
@testable import VMCore

/// Which guests have their clock set when their agent connects.
@MainActor
@Suite struct GuestClockTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-clock-\(UUID().uuidString)")
    private let provider = FakeProvider()

    private func makeMachine(family: GuestFamily) throws -> VirtualMachine {
        let configuration = VMConfiguration(name: "Test", os: GuestOS(family: family), engine: .qemu, cpuCount: 2, memorySize: 2 << 30, disks: [])
        let machine = try VirtualMachine(bundle: VMBundle.create(at: directory.appending(path: "Test.swiftvm"), configuration: configuration))
        machine.backendProvider = provider
        machine.isHostLocked = { false }
        return machine
    }

    /// Connects an agent and returns whether its guest's clock was set. The clock comes before the time
    /// zone, which this agent never manages to set and so is asked for each time it connects. `nil` when
    /// it wasn't.
    private func setsClockOnConnecting(to machine: VirtualMachine) async throws -> Bool? {
        machine.agent.stop()
        var descriptors: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let app = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        let guest = peer.fileDescriptor
        _ = fcntl(guest, F_SETNOSIGPIPE, 1)
        _ = ByteRelay.writeAll(ArraySlice(GuestMessageCoding.line(for: AgentMessage.hello(AgentHello(agent: "1.0", features: [GuestFeature.timeZone])))), to: guest)
        machine.agent.start { app }
        defer {
            machine.agent.stop()
            try? peer.close()
        }
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                var setsClock = false
                while let line = GuestJobLine.read(from: guest, timeout: 5) {
                    switch GuestMessageCoding.message(HostMessage.self, from: line) {
                    case .setClock(let id, _):
                        setsClock = true
                        _ = ByteRelay.writeAll(ArraySlice(GuestMessageCoding.line(for: AgentMessage.result(GuestRequestResult(id: id, ok: true)))), to: guest)
                    case .setTimeZone(let id, _):
                        _ = ByteRelay.writeAll(ArraySlice(GuestMessageCoding.line(for: AgentMessage.result(GuestRequestResult(id: id, ok: false)))), to: guest)
                        continuation.resume(returning: setsClock)
                        return
                    default:
                        continue
                    }
                }
                continuation.resume(returning: nil)
            }
        }
    }

    /// Windows reads its hardware clock, which starts in this Mac's local time, in its own time zone.
    @Test func aWindowsGuestHasItsClockSetOnceAfterEachStart() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine(family: .windows)
        for _ in 1...2 {
            await machine.start()
            #expect(try await setsClockOnConnecting(to: machine) == true)
            // Whoever sets another time in the guest afterwards keeps it when the agent connects again.
            #expect(try await setsClockOnConnecting(to: machine) == false)
            await machine.forceStop()
        }
    }

    @Test func aLinuxGuestKeepsItsClockAfterAStart() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let machine = try makeMachine(family: .linux)
        await machine.start()
        #expect(try await setsClockOnConnecting(to: machine) == false)
        await machine.forceStop()
    }
}
