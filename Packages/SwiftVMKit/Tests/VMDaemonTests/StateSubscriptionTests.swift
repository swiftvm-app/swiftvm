import Foundation
import SSHIntegration
import SwiftVMProtocol
import Testing
@testable import VMControl
import VMCore
@testable import VMDaemon
@testable import VMNetworking

@Suite struct StateSubscriptionTests {
    @Test func oneBatchPerWindowAndNothingWhenIdle() {
        let start = ContinuousClock.now
        let machine = UUID()
        let creation = UUID()
        var changes = StateCoalescer()
        #expect(changes.take().isEmpty)
        #expect(changes.mark(.machine(machine), now: start) == start + .milliseconds(100))
        #expect(changes.mark(.creation(creation), now: start + .milliseconds(20)) == nil)
        #expect(changes.mark(.machine(machine), now: start + .milliseconds(90)) == nil)
        #expect(changes.take() == [.machine(machine), .creation(creation)])
        #expect(changes.take().isEmpty)
        #expect(changes.mark(.host, now: start + .seconds(1)) == start + .milliseconds(1100))
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func subscriptionStartsWithASnapshotAndFollowsTheMachine(app: Bool) async throws {
        let directory = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try MachineHost(
            qemuInstallation: nil, guestAgentProgram: nil,
            ownership: LibraryOwnership(socketURL: directory.appending(path: "control.sock")), defaultsDomain: nil,
            sshWriter: SSHConfigWriter(generatedConfigURL: directory.appending(path: "ssh_config"), userConfigURL: directory.appending(path: ".ssh/config"))
        )
        let configuration = VMConfiguration(
            name: "Web", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [],
            networkInterfaces: [], ssh: .init(alias: "web", user: "username")
        )
        let bundle = try VMBundle.create(at: host.library.makeStagingBundleURL(), configuration: configuration)
        // Discarding a saved state exercises a real state transition without starting a guest.
        try Data().write(to: bundle.savedStateURL)
        let machine = try host.library.add(staged: bundle)

        var ends: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        let (server, client) = (ends[0], ends[1])
        defer { close(client) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        try #require(setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0)
        // Queue the complete request before serve reads it so no pool thread has to wait on the socket.
        var request = Data()
        if app {
            let hello = ControlRequest.hello(name: "App", features: [ProtocolHello.openWindow, ProtocolHello.appQuit])
            request.append(try JSONEncoder().encode(hello))
            request.append(UInt8(ascii: "\n"))
        }
        request.append(try JSONEncoder().encode(ControlRequest(command: .subscribe)))
        request.append(UInt8(ascii: "\n"))
        let sent = request.withUnsafeBytes { send(client, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        try #require(sent == request.count)
        let subscription = Task {
            await ControlServer.serve(
                server, handler: { await host.handle($0) }, streamHandler: { await host.openStream($0) }, afterQuit: nil
            )
        }

        if app {
            let hello = try JSONDecoder().decode(ControlResponse.self, from: await nextLine(client))
            try #require(hello.ok)
        }
        let response = try JSONDecoder().decode(ControlResponse.self, from: await nextLine(client))
        try #require(response.ok)
        guard case .snapshot(let snapshot) = try await StateEvent.read(nextLine(client)) else {
            Issue.record("Expected the initial snapshot.")
            return
        }
        #expect(snapshot.machines.map(\.state) == [.suspended])
        let open = ControlRequest(command: .open, machine: machine.name)
        if app {
            try #require(await host.handle(open).ok)
            #expect(try await StateEvent.read(nextLine(client)) == .openWindow(machine.id))
        } else {
            #expect(await host.handle(open).error == "Opening a window needs the SwiftVM app.")
        }
        machine.discardSavedState()
        try #require(machine.state == .stopped)
        let update = try await StateEvent.read(nextLine(client))
        #expect(update == .machine(host.snapshot(of: machine)))

        // A subnet change must reach the client even when no machine has a reservation to remap.
        let network = try #require(host.networkManager)
        let subnet = try #require(IPv4Subnet("192.0.2.0/24"))
        network.move(to: subnet)
        guard case .host(let moved) = try await StateEvent.read(nextLine(client)) else {
            Issue.record("Expected the new host subnet.")
            return
        }
        #expect(moved.subnet == subnet.description)
        #expect(moved.hostAddress == subnet.hostAddress.description)
        let quit = Task { await host.handle(ControlRequest(command: .quit)) }
        if app {
            guard case .appQuit = try await StateEvent.read(nextLine(client)) else {
                Issue.record("Expected a request to quit.")
                return
            }
        } else {
            #expect(await quit.value.ok)
        }
        shutdown(client, SHUT_RDWR)
        await subscription.value
        #expect(await quit.value.ok)
        #expect(host.appClients.allObjects.isEmpty)
    }

    private func nextLine(_ client: Int32) async throws -> Data {
        let data = await withCheckedContinuation { done in
            Thread.detachNewThread { done.resume(returning: ControlSocket.readLine(from: client)) }
        }
        return try #require(data)
    }
}
