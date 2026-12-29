import DiskTools
import Foundation
import Installers
import SwiftVMProtocol
import Testing
import VMControl
import VMCore
@testable import VMDaemon
@testable import VMNetworking

/// Has machines join the network and leave it as the engines do, without a guest.
@MainActor
private final class NetworkedBackends: VMBackendProvider {
    private unowned let host: MachineHost

    init(host: MachineHost) { self.host = host }

    func makeBackend(for machine: VirtualMachine, console: SerialConsole.GuestEnd, ownership: PackageOwnership) async throws -> any VMBackend {
        try await host.backendProvider?.prepareMachine?(machine)
        _ = try await host.networkManager?.acquireDefaultNetwork(for: machine.id)
        return ClientBackend()
    }

    func backendDidStop(for machine: VirtualMachine) { host.networkManager?.release(user: machine.id) }
}

@MainActor
@Suite struct NetworkReservationTests {
    private let directory = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)

    /// A host whose network comes up without vmnet, with every reservation of its plan in effect.
    private func makeHost() throws -> MachineHost {
        let host = try MachineHost(
            qemuInstallation: nil, guestAgentProgram: nil,
            ownership: LibraryOwnership(socketURL: directory.appending(path: "control.sock")), defaultsDomain: nil
        )
        host.library.onChange = nil
        host.leasesURL = directory.appending(path: "leases")
        try #require(host.networkManager).makeNetwork = { subnet, plan in
            VmnetNetwork(
                reference: OpaquePointer(Unmanaged.passRetained(NSObject()).toOpaque()), subnet: subnet,
                reservations: Dictionary(plan.reservations.map { ($0.macAddress, $0.address) }) { first, _ in first }
            )
        }
        return host
    }

    private func configuration(named name: String, interface: NetworkInterfaceConfiguration = .init()) -> VMConfiguration {
        VMConfiguration(
            name: name, os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [],
            networkInterfaces: [interface], ssh: SSHConfiguration(alias: name, user: "username"),
            installation: InstallationConfiguration(attachesSeedImage: true)
        )
    }

    private func create(_ name: String, on host: MachineHost) throws -> VirtualMachine {
        let configuration = configuration(named: name)
        let staged = try VMBundle.create(at: host.library.makeStagingBundleURL(), configuration: configuration)
        try CloudInitSeed(
            hostName: name, userName: "username", password: "password",
            macAddress: configuration.networkInterfaces[0].macAddress, guestAgentInstaller: nil
        ).writeImage(to: staged.seedImageURL)
        return try host.addToLibrary(staged: staged)
    }

    /// The machine's address, if the live network has it reserved for the machine's MAC address.
    private func reservedAddress(of machine: VirtualMachine, on host: MachineHost) throws -> String? {
        let interface = machine.configuration.networkInterfaces[0]
        let reserved = host.networkManager?.activeReservation(for: try #require(MACAddress(interface.macAddress)))?.description
        return reserved == interface.ipv4Address ? reserved : nil
    }

    @Test func machinesAddedWhileTheNetworkIsUpHaveReservationsInEffect() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let running = try create("running", on: host)
        let before = running.configuration.networkInterfaces
        _ = try await #require(host.networkManager).acquireDefaultNetwork(for: running.id)

        let created = try create("created", on: host)
        let cloned = try await host.duplicate(running, named: "cloned")
        let template = try await host.templates.save(running, named: "Base")
        let creation = host.create(TemplateCreateRequest(name: "templated", template: template))
        await creation.task?.value
        let templated = try #require(host.library.machines.first { $0.name == "templated" })

        #expect(running.configuration.networkInterfaces == before)
        let addresses = try [running, created, cloned, templated].map { try #require(try reservedAddress(of: $0, on: host)) }
        #expect(Set(addresses).count == 4)

        // A Linux guest looks for its card by the MAC address on its setup disc.
        for machine in [created, cloned] {
            try await host.backendProvider?.prepareMachine?(machine)
            let network = try ISOImageBuilder.text(of: "network-config", in: machine.bundle.seedImageURL)
            #expect(network.contains(machine.configuration.networkInterfaces[0].macAddress))
        }
    }

    /// Has a machine go to the Trash or come back from it as in the Finder, and the library look at it.
    private func move(_ bundle: URL, to folder: String, on host: MachineHost) throws -> URL {
        let folder = folder == "Machines" ? host.library.machinesDirectory : directory.appending(path: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appending(path: bundle.lastPathComponent)
        try FileManager.default.moveItem(at: bundle, to: destination)
        host.library.load()
        return destination
    }

    @Test func anyNumberOfMachinesCanComeAndGoWhileTheNetworkIsUp() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let running = try create("running", on: host)
        _ = try await #require(host.networkManager).acquireDefaultNetwork(for: running.id)
        let kept = running.configuration.networkInterfaces

        let first = try create("first", on: host)
        let old = first.configuration.networkInterfaces[0]
        let trashed = try move(first.bundle.url, to: ".Trash", on: host)
        #expect(host.library.machine(id: first.id) == nil)
        // What is in the Trash can come back, so its addresses are used again only when no others are left.
        // The other 63 are taken without a machine each, which would keep the main actor from other tests.
        var taken: Set = [old.macAddress]
        for _ in 1..<64 {
            let reservation = try #require(host.takeReservation())
            #expect(taken.insert(reservation.macAddress.description).inserted)
            #expect(reservation.address.description != kept[0].ipv4Address)
        }

        // One in the Trash had what the newest machine has now.
        let newest = try create("newest", on: host)
        let before = newest.configuration.networkInterfaces
        #expect(before[0].macAddress == old.macAddress)
        _ = try move(trashed, to: "Machines", on: host)
        let back = try #require(host.library.machines.first { $0.id != running.id && $0.id != newest.id })
        let interface = back.configuration.networkInterfaces[0]
        #expect(interface.macAddress != old.macAddress)
        #expect(interface.ipv4Address != old.ipv4Address)
        #expect(try reservedAddress(of: back, on: host) != nil)
        #expect(back.notice?.message.contains(interface.macAddress) == true)
        #expect(try ISOImageBuilder.text(of: "network-config", in: back.bundle.seedImageURL).contains(interface.macAddress))
        #expect(newest.configuration.networkInterfaces == before)
        #expect(running.configuration.networkInterfaces == kept)

        // One whose addresses are still its own keeps them.
        let latest = try create("latest", on: host)
        let url = try move(latest.bundle.url, to: ".Trash", on: host)
        #expect(host.library.machine(id: latest.id) == nil)
        _ = try move(url, to: "Machines", on: host)
        #expect(host.library.machine(id: latest.id)?.configuration.networkInterfaces == latest.configuration.networkInterfaces)
    }

    @Test func aGuestWithoutAReservationKeepsTheAddressItWasHanded() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let backends = NetworkedBackends(host: host)
        host.library.backendProvider = backends
        let running = try create("running", on: host)
        await running.start()
        let next = try #require(host.networkManager?.liveDefaultNetwork?.reservations.values.max())
        host.observedAddresses[running.id] = next.description
        let created = try create("created", on: host)
        #expect(created.configuration.networkInterfaces[0].ipv4Address != next.description)
        #expect(try reservedAddress(of: created, on: host) != nil)
        withExtendedLifetime(backends) {}
    }

    @Test func aSuspendedMachineThatComesBackChangesItsCardOnceItHasStopped() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let existing = try create("existing", on: host)
        let interface = existing.configuration.networkInterfaces[0]
        let bundle = try VMBundle.create(
            at: host.library.machinesDirectory.appending(path: "back.swiftvm", directoryHint: .isDirectory),
            configuration: configuration(named: "back", interface: .init(macAddress: interface.macAddress, ipv4Address: interface.ipv4Address))
        )
        try Data().write(to: bundle.savedStateURL)
        host.library.load()
        let back = try #require(host.library.machines.first { $0.name == "back" })
        // Its memory only resumes with the card it was saved with.
        #expect(back.configuration.networkInterfaces[0].macAddress == interface.macAddress)
        #expect(back.notice != nil)

        back.discardSavedState()
        let deadline = ContinuousClock.now + .seconds(5)
        while back.configuration.networkInterfaces[0].macAddress == interface.macAddress, ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(back.configuration.networkInterfaces[0].macAddress != interface.macAddress)
        #expect(back.configuration.networkInterfaces[0].ipv4Address != interface.ipv4Address)
        #expect(existing.configuration.networkInterfaces[0] == interface)
    }

    @Test func machinesThatWereInTheLibraryKeepTheirMACAddressesAsTheAppStarts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let interface = NetworkInterfaceConfiguration(ipv4Address: "192.168.230.10")
        func write(_ name: String, _ interface: NetworkInterfaceConfiguration) throws {
            _ = try VMBundle.create(
                at: directory.appending(path: "Machines/\(name).swiftvm", directoryHint: .isDirectory),
                configuration: configuration(named: name, interface: interface)
            )
        }
        try write("a", interface)
        try write("b", .init(macAddress: interface.macAddress, ipv4Address: interface.ipv4Address))
        // Lists both, as a version that let them share a MAC address did.
        VMLibrary(rootDirectory: directory).load()
        try write("c", .init(macAddress: interface.macAddress, ipv4Address: interface.ipv4Address))

        let host = try makeHost()
        let interfaces = host.library.machines.sorted { $0.name < $1.name }.map { $0.configuration.networkInterfaces[0] }
        try #require(interfaces.count == 3)
        #expect(interfaces[0].macAddress == interface.macAddress)
        #expect(interfaces[1].macAddress == interface.macAddress)
        // One that was put into the machines folder since is new to the library.
        #expect(interfaces[2].macAddress != interface.macAddress)
    }

    @Test func aMachineKeepsItsAddressWhileTheSuspendedOneThatSharesItWaits() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["a", "b"] {
            let bundle = try VMBundle.create(
                at: directory.appending(path: "Machines/\(name).swiftvm", directoryHint: .isDirectory),
                configuration: configuration(named: name, interface: .init(ipv4Address: "192.168.230.10"))
            )
            if name == "b" { try Data().write(to: bundle.savedStateURL) }
        }
        let host = try makeHost()
        let first = try #require(host.library.machines.first { $0.name == "a" }).configuration.networkInterfaces[0]
        let suspended = try #require(host.library.machines.first { $0.name == "b" })
        let shared = suspended.configuration.networkInterfaces[0].ipv4Address
        #expect(first.ipv4Address == shared)
        #expect(suspended.notice != nil)

        // Only the address is another's. The MAC address stays its own, also when a machine is added with it.
        let macAddress = suspended.configuration.networkInterfaces[0].macAddress
        let added = try host.library.add(VMBundle.create(
            at: directory.appending(path: "Elsewhere/c.swiftvm", directoryHint: .isDirectory),
            configuration: configuration(named: "c", interface: .init(macAddress: macAddress))
        ))
        #expect(added.configuration.networkInterfaces[0].macAddress != macAddress)

        suspended.discardSavedState()
        let deadline = ContinuousClock.now + .seconds(5)
        while suspended.configuration.networkInterfaces[0].ipv4Address == shared, ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(suspended.configuration.networkInterfaces[0].ipv4Address != shared)
        #expect(suspended.configuration.networkInterfaces[0].macAddress == macAddress)
        #expect(suspended.notice == nil)
    }

    @Test func aRevertedMachineGivesUpAMACAddressThatBelongsToAnother() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let machine = try create("reverted", on: host)
        let old = machine.configuration.networkInterfaces[0].macAddress
        let snapshot = try await machine.takeSnapshot(named: "Before")
        try host.setMACAddress("02:11:22:33:44:55", for: machine)
        let other = try create("other", on: host)
        try host.setMACAddress(old, for: other)

        let response = await host.handle(ControlRequest(command: .revert, machine: machine.name, snapshot: snapshot.id.uuidString))
        #expect(response.ok)
        #expect(machine.configuration.networkInterfaces[0].macAddress != old)
        #expect(other.configuration.networkInterfaces[0].macAddress == old)
    }

    @Test func anAddedMachineGivesUpOnlyWhatBelongsToAnother() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let existing = try create("existing", on: host)
        let taken = existing.configuration.networkInterfaces[0]
        func add(_ name: String, _ interface: NetworkInterfaceConfiguration) async throws -> NetworkInterfaceConfiguration {
            let bundle = try VMBundle.create(
                at: directory.appending(path: "Elsewhere/\(name).swiftvm", directoryHint: .isDirectory),
                configuration: configuration(named: name, interface: interface)
            )
            #expect(await host.handle(ControlRequest(command: .addMachine, location: bundle.url.path)).ok)
            return try #require(host.library.machines.first { $0.name == name }).configuration.networkInterfaces[0]
        }

        let own = NetworkInterfaceConfiguration(ipv4Address: taken.ipv4Address)
        let sameAddress = try await add("same-address", own)
        #expect(sameAddress.macAddress == own.macAddress)
        #expect(sameAddress.ipv4Address != nil && sameAddress.ipv4Address != taken.ipv4Address)

        let sameCard = try await add("same-card", .init(macAddress: taken.macAddress, ipv4Address: taken.ipv4Address))
        #expect(sameCard.macAddress != taken.macAddress)
        #expect(Set([taken, sameAddress, sameCard].map(\.ipv4Address)).count == 3)
        #expect(existing.configuration.networkInterfaces[0] == taken)
    }

    // MARK: Starting

    /// Writes the lease database with an expired lease of another client for each of `hosts`, and with one
    /// for each of `own`.
    private func writeLeases(_ hosts: ClosedRange<Int>, own: [(machine: VirtualMachine, host: Int)] = [], on host: MachineHost) throws {
        let network = try #require(host.networkManager).defaultSubnet.network.rawValue
        let others = hosts.filter { number in !own.contains { $0.host == number } }.map { ($0, "2:0:0:0:1:\(String($0, radix: 16))") }
        let records = others + own.map { ($0.host, $0.machine.configuration.networkInterfaces[0].macAddress) }
        try records.map { number, macAddress in
            let address = IPv4Address(rawValue: network + UInt32(number))
            return "{\n\tip_address=\(address)\n\thw_address=1,\(macAddress)\n\tidentifier=1,\(macAddress)\n\tlease=0x6718c1f0\n}\n"
        }.joined().write(to: host.leasesURL, atomically: true, encoding: .utf8)
    }

    /// A machine that runs, and one whose MAC address was changed since, which has no reservation.
    private func startOneAndChangeAnother(on host: MachineHost) async throws -> (running: VirtualMachine, changed: VirtualMachine) {
        let running = try create("running", on: host)
        let changed = try create("changed", on: host)
        await running.start()
        try #require(running.state == .running)
        try host.setMACAddress("02:11:22:33:44:55", for: changed)
        return (running, changed)
    }

    @Test func aMachineWithoutAReservationWaitsWhileItCouldGetAnAddressInUse() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let backends = NetworkedBackends(host: host)
        host.library.backendProvider = backends
        try writeLeases(2...254, on: host)
        let (running, changed) = try await startOneAndChangeAnother(on: host)

        await changed.start()
        #expect(changed.state == .stopped)
        #expect(changed.lastError?.message.contains("Shut down all virtual machines") == true)
        #expect(running.state == .running)
        // Those that have a reservation start, however full the pool is.
        let created = try create("created", on: host)
        await created.start()
        #expect(created.state == .running)

        // What the message says to do works.
        await running.forceStop()
        await created.forceStop()
        #expect(host.networkManager?.isActive == false)
        await running.start()
        await changed.start()
        #expect(running.state == .running)
        #expect(changed.state == .running)
        withExtendedLifetime(backends) {}
    }

    /// `nil` stands for a Mac that has never leased an address, which has no lease database.
    @Test(arguments: [nil, 2...30, 2...200]) func aMachineWithoutAReservationStartsWhileAddressesAreLeft(leased: ClosedRange<Int>?) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let backends = NetworkedBackends(host: host)
        host.library.backendProvider = backends
        if let leased { try writeLeases(leased, on: host) }
        let (_, changed) = try await startOneAndChangeAnother(on: host)
        await changed.start()
        #expect(changed.state == .running, "\(changed.lastError?.message ?? "")")
        withExtendedLifetime(backends) {}
    }

    @Test func theAddressOnRecordForAMachineDecidesWhetherItStarts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let backends = NetworkedBackends(host: host)
        host.library.backendProvider = backends
        try writeLeases(2...254, on: host)
        let (running, changed) = try await startOneAndChangeAnother(on: host)
        let taken = try #require(running.configuration.networkInterfaces[0].ipv4Address.flatMap(IPv4Address.init))

        try writeLeases(2...254, own: [(changed, Int(taken.rawValue & 0xFF))], on: host)
        await changed.start()
        #expect(changed.state == .stopped)
        #expect(changed.lastError?.message.contains("“running”") == true)

        // The spare address it has now isn't given to a machine that is created.
        let spare = try #require(host.networkManager?.liveDefaultNetwork?.reservations.values.max())
        try writeLeases(2...254, own: [(changed, Int(spare.rawValue & 0xFF))], on: host)
        await changed.start()
        #expect(changed.state == .running)
        let created = try create("created", on: host)
        #expect(created.configuration.networkInterfaces[0].ipv4Address != spare.description)
        withExtendedLifetime(backends) {}
    }

    @Test func withoutTheLeasesOnlyMachinesWithAReservationStart() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let backends = NetworkedBackends(host: host)
        host.library.backendProvider = backends
        // A folder can't be read as a file.
        host.leasesURL = directory
        let (_, changed) = try await startOneAndChangeAnother(on: host)
        await changed.start()
        #expect(changed.state == .stopped)
        #expect(changed.lastError?.message.contains("can't tell") == true)
        let created = try create("created", on: host)
        await created.start()
        #expect(created.state == .running)
        withExtendedLifetime(backends) {}
    }

    @Test func aMachineWaitsForTheOneThatHasItsReservedAddress() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let backends = NetworkedBackends(host: host)
        host.library.backendProvider = backends
        let running = try create("running", on: host)
        let reserved = try create("reserved", on: host)
        await running.start()
        let network = try #require(host.networkManager?.liveDefaultNetwork)
        // Nothing is awaited from here on: the address monitor would replace what was observed.

        // The lease of a deleted machine with the same host name can look like the running one's.
        let address = try #require(reserved.configuration.networkInterfaces[0].ipv4Address)
        host.observedAddresses[running.id] = address
        try host.checkAddress(of: reserved, on: network)

        // One that was resumed can have an address that it was leased before it had a reservation.
        let taken = try #require(IPv4Address(address))
        try writeLeases(2...30, own: [(running, Int(taken.rawValue & 0xFF))], on: host)
        #expect(throws: AddressClash.self) { try host.checkAddress(of: reserved, on: network) }
        try FileManager.default.removeItem(at: host.leasesURL)

        // A guest that doesn't identify itself by MAC address can be anywhere, and says so once it answers.
        host.lastSeenAddresses[running.id] = address
        #expect(throws: AddressClash.self) { try host.checkAddress(of: reserved, on: network) }
        withExtendedLifetime(backends) {}
    }

    @Test func aMachineWaitsForTheOneThatWasResumedWithItsAddress() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let backends = NetworkedBackends(host: host)
        host.library.backendProvider = backends
        let machine = try create("machine", on: host)
        let bundle = try VMBundle.create(
            at: host.library.machinesDirectory.appending(path: "resumed.swiftvm", directoryHint: .isDirectory),
            configuration: configuration(named: "resumed", interface: .init(ipv4Address: host.allocateAddress()?.description))
        )
        try Data("memory".utf8).write(to: bundle.savedStateURL)
        try Data("variables".utf8).write(to: bundle.efiVariableStoreURL)
        host.library.load()
        let resumed = try #require(host.library.machines.first { $0.name == "resumed" })
        // It was suspended with an address that is reserved for the other one by now.
        let address = try #require(machine.configuration.networkInterfaces[0].ipv4Address)
        let macAddress = resumed.configuration.networkInterfaces[0].macAddress
        try "{\n\tip_address=\(address)\n\thw_address=1,\(macAddress)\n\tidentifier=1,\(macAddress)\n\tlease=0x7fffffff\n}\n"
            .write(to: host.leasesURL, atomically: true, encoding: .utf8)

        await resumed.start()
        try #require(resumed.state == .running, "\(resumed.lastError?.message ?? "")")
        let network = try #require(host.networkManager?.liveDefaultNetwork)
        try FileManager.default.removeItem(at: host.leasesURL)
        let reserved = resumed.configuration.networkInterfaces[0].ipv4Address
        // Nothing is known of it yet, and then only what is reserved for it.
        for observed in [nil, reserved] {
            host.observedAddresses[resumed.id] = observed
            #expect(throws: AddressClash.self) { try host.checkAddress(of: machine, on: network) }
        }
        host.lastSeenAddresses[resumed.id] = reserved
        try host.checkAddress(of: machine, on: network)
        withExtendedLifetime(backends) {}
    }

    @Test(arguments: [true, false]) func aSuspendedMachineWaitsForTheOneThatHasItsAddress(sharesCard: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try makeHost()
        let backends = NetworkedBackends(host: host)
        host.library.backendProvider = backends
        let existing = try create("existing", on: host)
        let taken = existing.configuration.networkInterfaces[0]
        await existing.start()

        let interface = sharesCard ? NetworkInterfaceConfiguration(macAddress: taken.macAddress, ipv4Address: taken.ipv4Address) : .init(ipv4Address: taken.ipv4Address)
        let bundle = try VMBundle.create(
            at: host.library.machinesDirectory.appending(path: "back.swiftvm", directoryHint: .isDirectory),
            configuration: configuration(named: "back", interface: interface)
        )
        try Data("memory".utf8).write(to: bundle.savedStateURL)
        try Data("variables".utf8).write(to: bundle.efiVariableStoreURL)
        host.library.load()
        let back = try #require(host.library.machines.first { $0.name == "back" })

        await back.start()
        #expect(back.state == .suspended)
        #expect(back.lastError?.message.contains("Shut down “existing” first") == true)
        #expect(back.lastError?.message.contains("MAC address") == sharesCard)
        #expect(try Data(contentsOf: bundle.savedStateURL) == Data("memory".utf8))

        await existing.forceStop()
        await back.start()
        #expect(back.state == .running, "\(back.lastError?.message ?? "")")
        withExtendedLifetime(backends) {}
    }
}
