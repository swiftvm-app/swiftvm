import DiskTools
import Foundation
import Installers
import SwiftVMProtocol
import Testing
import VMControl
import VMCore
@testable import VMDaemon

@MainActor
@Suite struct ControlServiceTests {
    @Test func commandsUseTheSharedMachineLibrary() async throws {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appending(path: "swiftvm-tests-\(UUID().uuidString)", directoryHint: .isDirectory).standardizedFileURL
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try MachineHost(
            qemuInstallation: nil, guestAgentProgram: nil,
            ownership: LibraryOwnership(socketURL: directory.appending(path: "control.sock")), defaultsDomain: nil
        )
        try #require(host.library.rootDirectory == directory)
        host.library.onChange = nil

        let disk = DiskConfiguration(fileName: "disk.img", capacity: 1 << 20, format: .raw)
        let configuration = VMConfiguration(
            name: "Original", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 4 << 30,
            disks: [disk], ssh: SSHConfiguration(alias: "base")
        )
        let bundle = try VMBundle.create(at: host.library.makeStagingBundleURL(), configuration: configuration)
        try Data("disk".utf8).write(to: bundle.diskURL(for: disk))
        let original = try host.library.add(staged: bundle)
        let template = try await host.templates.save(original, named: "Base")

        try await theCommandLineSeesAndFreesTheNamesThatCreationsHold(host: host, template: template)
        try await bridgedMachinesKeepLANAddressesSeparateFromSharedReservations(host: host)
        try await changingMACAddressesKeepsTheBundleAndFirstBootNetworkTogether(host: host)
        try await singleShutdownNeverSelectsAMachineByAnUnsetAlias(host: host)
        try await deletingAMachineOnlyReportsItsOwnErrors(host: host)
        await openAndQuitUseTheAppsHooks(host: host, machine: original)
    }

    private func deletingAMachineOnlyReportsItsOwnErrors(host: MachineHost) async throws {
        try host.settings.setDeletesMachinesPermanently(true)
        let configuration = VMConfiguration(name: "Temporary", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [])
        let staged = try VMBundle.create(at: host.library.makeStagingBundleURL(), configuration: configuration)
        let machine = try host.library.add(staged: staged)
        let warning = VMErrorInfo(title: "Settings couldn't be read", message: "Damaged settings.json")
        host.generalError = warning
        let request = ControlRequest(command: .delete, machine: machine.name)

        try await machine.whileStopped(.duplicating) {
            let busy = await host.handle(request)
            #expect(!busy.ok)
            #expect(busy.error == VMError.busy(name: machine.name, .duplicating).localizedDescription)
            #expect(host.generalError?.id == warning.id)
        }
        let deleted = await host.handle(request)
        #expect(deleted.ok)
        #expect(host.library.machine(id: machine.id) == nil)
        #expect(host.generalError?.id == warning.id)
    }

    private func openAndQuitUseTheAppsHooks(host: MachineHost, machine: VirtualMachine) async {
        let open = ControlRequest(command: .open, machine: machine.name)
        let unavailable = await host.handle(open)
        #expect(!unavailable.ok)
        #expect(unavailable.error?.contains("SwiftVM app") == true)
        host.showMachine = { requested, activate in requested === machine && !activate }
        #expect(await host.handle(open).ok)

        var askedToQuit = false
        host.onQuitUnattended = { askedToQuit = true }
        host.isShowingModal = { true }
        let quit = ControlRequest(command: .quit)
        #expect(await !host.handle(quit).ok)
        #expect(!askedToQuit)
        host.isShowingModal = { false }
        #expect(await host.handle(quit).ok)
        #expect(askedToQuit)
        #expect(!host.library.allowsStarting)
    }

    private func singleShutdownNeverSelectsAMachineByAnUnsetAlias(host: MachineHost) async throws {
        let configuration = VMConfiguration(name: "No alias", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [])
        let staged = try VMBundle.create(at: host.library.makeStagingBundleURL(), configuration: configuration)
        let machine = try host.library.add(staged: staged)
        defer { try? host.library.remove(machine, movingToTrash: false) }
        try #require(machine.configuration.ssh.alias.isEmpty)
        machine.lastError = VMErrorInfo(title: "Keep", message: "Existing evidence")
        let empty = await host.handle(ControlRequest(command: .shutdownOnce, machine: "", shutdownMechanism: "power-button"))
        #expect(!empty.ok)
        #expect(empty.shutdown == nil)
        let named = await host.handle(ControlRequest(command: .shutdownOnce, machine: machine.name, shutdownMechanism: "power-button"))
        #expect(named.shutdown?.delivery == "already-stopped")
        #expect(machine.lastError?.message == "Existing evidence")
    }

    private func bridgedMachinesKeepLANAddressesSeparateFromSharedReservations(host: MachineHost) async throws {
        let configuration = VMConfiguration(
            name: "Bridged", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [],
            networkInterfaces: [NetworkInterfaceConfiguration(bridgedInterfaceIdentifier: "en7")],
            ssh: SSHConfiguration(alias: "bridged", user: "username")
        )
        let staged = try VMBundle.create(at: host.library.makeStagingBundleURL(), configuration: configuration)
        let machine = try host.addToLibrary(staged: staged)
        defer { try? host.library.remove(machine, movingToTrash: false) }
        // Cloning a bridged template must not allocate an address from the shared subnet.
        #expect(machine.configuration.networkInterfaces[0].ipv4Address == nil)
        try machine.updateConfiguration { $0.networkInterfaces[0].ipv4Address = "10.23.0.99" }
        #expect(host.address(for: machine) == nil)

        let info = await host.handle(ControlRequest(command: .info, machine: machine.id.uuidString))
        #expect(info.machines.first?.details?.bridgedInterfaceIdentifier == "en7")
        #expect(info.machines.first?.address == nil)
        let missing = await host.handle(ControlRequest(command: .network, machine: machine.id.uuidString, networkMode: "bridged"))
        #expect(!missing.ok)
        let invalid = await host.handle(ControlRequest(command: .network, machine: machine.id.uuidString, networkMode: "unknown"))
        #expect(!invalid.ok)
        #expect(machine.configuration.networkInterfaces[0].bridgedInterfaceIdentifier == "en7")

        let shared = await host.handle(ControlRequest(command: .network, machine: machine.id.uuidString, networkMode: "shared"))
        #expect(shared.ok)
        #expect(shared.machines.first?.details?.networkMode == "shared")
        #expect(machine.configuration.networkInterfaces[0].usesSharedNetwork)
        #expect(host.address(for: machine) != nil)
        #expect(host.address(for: machine) != "10.23.0.99")

        let network = try #require(host.networkManager)
        let current = network.defaultSubnet
        let old = current.description == "192.168.230.0/24" ? "192.168.231" : "192.168.230"
        try machine.updateConfiguration { $0.networkInterfaces[0].ipv4Address = "\(old).42" }
        // On relaunch there is no subnet-change callback to tell us which move the package missed.
        let reloaded = try VirtualMachine(bundle: machine.bundle)
        try await host.backendProvider?.prepareMachine?(reloaded)
        #expect(current.contains(try #require(reloaded.configuration.networkInterfaces[0].ipv4Address.flatMap { .init($0) })))
        try reloaded.updateConfiguration { $0.networkInterfaces[0].ipv4Address = "\(old).42" }
        do {
            let owner = try PackageOwnership(in: machine.bundle, configuration: machine.configuration)
            network.onDefaultSubnetChange?(.init("\(old).0/24")!, current)
            #expect(machine.lastError != nil)
            #expect(try machine.bundle.loadConfiguration().networkInterfaces[0].ipv4Address == "\(old).42")
            // A live network only accepts reservations at creation, not when this machine joins it.
            let pending = try #require(network.planProvider?().reservations.first { $0.address.description.hasSuffix(".42") })
            #expect(current.contains(pending.address))
            withExtendedLifetime(owner) {}
        }
        try await host.backendProvider?.prepareMachine?(machine)
        let reserved = try #require(network.planProvider?().reservations.first { $0.address.description.hasSuffix(".42") })
        #expect(current.contains(reserved.address))
        #expect(try machine.bundle.loadConfiguration().networkInterfaces[0].ipv4Address == reserved.address.description)
    }

    private func changingMACAddressesKeepsTheBundleAndFirstBootNetworkTogether(host: MachineHost) async throws {
        let configuration = VMConfiguration(
            name: "Custom MAC", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [],
            networkInterfaces: [NetworkInterfaceConfiguration(macAddress: "02:11:22:33:44:55")],
            ssh: SSHConfiguration(alias: "custom-mac", user: "username"),
            installation: InstallationConfiguration(attachesSeedImage: true)
        )
        let staged = try VMBundle.create(at: host.library.makeStagingBundleURL(), configuration: configuration)
        let seed = CloudInitSeed(
            hostName: "custom-mac", userName: "username", password: "password",
            macAddress: configuration.networkInterfaces[0].macAddress, guestAgentInstaller: nil
        )
        try seed.writeImage(to: staged.seedImageURL)
        let machine = try host.addToLibrary(staged: staged)
        defer { try? host.library.remove(machine, movingToTrash: false) }
        let before = machine.configuration.networkInterfaces[0]
        let snapshot = try await machine.takeSnapshot(named: "Before first boot")
        let request = ControlRequest(command: .network, machine: machine.id.uuidString, networkMode: "mac", macAddress: " 02:AA:BB:CC:DD:EE\n")
        let response = await host.handle(try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(request)))
        try #require(response.ok)
        #expect(response.machines.first?.details?.macAddress == "02:aa:bb:cc:dd:ee")
        var expected = before
        expected.macAddress = "02:aa:bb:cc:dd:ee"
        #expect(try machine.bundle.loadConfiguration().networkInterfaces == [expected])
        #expect(try ISOImageBuilder.text(of: "meta-data", in: machine.bundle.seedImageURL) == seed.metaData)
        #expect(try ISOImageBuilder.text(of: "user-data", in: machine.bundle.seedImageURL) == seed.userData)
        let network = try ISOImageBuilder.text(of: "network-config", in: machine.bundle.seedImageURL)
        #expect(network.contains("macaddress: \"02:aa:bb:cc:dd:ee\""))
        #expect(!network.contains(before.macAddress))

        let savedSeed = try Data(contentsOf: machine.bundle.seedImageURL)
        // Even a write followed by a rollback would replace the running guest's setup disc.
        do {
            let owner = try PackageOwnership(in: machine.bundle, configuration: machine.configuration)
            let seed = machine.bundle.seedImageURL
            let before = try seed.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            #expect(throws: PackageOwnership.Problem.inUse) { try host.setMACAddress("02:11:22:33:44:77", for: machine) }
            let after = try seed.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            #expect(try #require(before).isEqual(after))
            withExtendedLifetime(owner) {}
        }
        for invalid in ["", "02:11:22:33:44", "02:11:22:33:44:gg", "2:11:22:33:44:55", "+2:11:22:33:44:55", "00:00:00:00:00:00", "01:11:22:33:44:55", "ff:ff:ff:ff:ff:ff"] {
            #expect(throws: VMError.self) { try host.setMACAddress(invalid, for: machine) }
        }
        let missing = await host.handle(ControlRequest(command: .network, machine: machine.id.uuidString, networkMode: "mac"))
        #expect(!missing.ok)
        let mixed = await host.handle(ControlRequest(command: .network, machine: machine.id.uuidString, networkMode: "shared", macAddress: "02:11:22:33:44:66"))
        #expect(!mixed.ok)
        #expect(machine.configuration.networkInterfaces == [expected])
        #expect(try Data(contentsOf: machine.bundle.seedImageURL) == savedSeed)

        // A second machine's address is taken, even while that machine is shut down.
        let other = try #require(host.library.machines.first { $0.name == "Original" })
        #expect(throws: VMError.self) { try host.setMACAddress("02:11:22:33:44:66", for: other) }
        try other.updateConfiguration { $0.networkInterfaces = [NetworkInterfaceConfiguration(macAddress: "02:11:22:33:44:66")] }
        #expect(throws: VMError.self) { try host.setMACAddress("02:11:22:33:44:66", for: machine) }
        try await machine.whileStopped(.duplicating) { () -> Void in
            #expect(throws: VMError.self) { try host.setMACAddress("02:11:22:33:44:77", for: machine) }
        }

        // A broken setup disc leaves the address alone, rather than saving a card setup can't find.
        try Data("not an ISO".utf8).write(to: machine.bundle.seedImageURL)
        #expect(throws: (any Error).self) { try host.setMACAddress("02:11:22:33:44:77", for: machine) }
        #expect(machine.configuration.networkInterfaces == [expected])
        try savedSeed.write(to: machine.bundle.seedImageURL)

        // If settings cannot be saved after rewriting the seed, both keep the old address.
        try FileManager.default.removeItem(at: machine.bundle.configurationURL)
        try FileManager.default.createDirectory(at: machine.bundle.configurationURL, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try host.setMACAddress("02:11:22:33:44:77", for: machine) }
        #expect(machine.configuration.networkInterfaces == [expected])
        #expect(try Data(contentsOf: machine.bundle.seedImageURL) == savedSeed)
        try FileManager.default.removeItem(at: machine.bundle.configurationURL)
        try machine.bundle.save(machine.configuration)

        // Snapshots restore the card they were taken with, while the seed is shared between snapshots.
        try await machine.revert(to: snapshot)
        #expect(machine.configuration.networkInterfaces[0].macAddress == before.macAddress)
        let prepare = try #require(host.backendProvider?.prepareMachine)
        try await prepare(machine)
        #expect(try ISOImageBuilder.text(of: "network-config", in: machine.bundle.seedImageURL) == seed.networkConfig)
        #expect(try ISOImageBuilder.text(of: "meta-data", in: machine.bundle.seedImageURL) == seed.metaData)
        #expect(try ISOImageBuilder.text(of: "user-data", in: machine.bundle.seedImageURL) == seed.userData)
        // Removing setup media has always been allowed; neither editing nor starting puts it back.
        try FileManager.default.removeItem(at: machine.bundle.seedImageURL)
        try host.setMACAddress("02:11:22:33:44:77", for: machine)
        try await prepare(machine)
        #expect(try machine.bundle.loadConfiguration().networkInterfaces[0].macAddress == "02:11:22:33:44:77")
        #expect(!FileManager.default.fileExists(atPath: machine.bundle.seedImageURL.path))
    }

    /// A creation holds its name before there is a machine: `list` shows it, and `delete` lets it go,
    /// whether it is still working, as one is that a stopped `swiftvm create` left behind, or failed.
    private func theCommandLineSeesAndFreesTheNamesThatCreationsHold(host: MachineHost, template: VMTemplate) async throws {
        let staging = VMLibrary.stagingDirectory(in: host.library.machinesDirectory)
        try Data().write(to: staging)
        let failed = host.create(TemplateCreateRequest(name: "Broken One", template: template))
        await failed.task?.value
        try #require(failed.errorMessage != nil)
        try FileManager.default.removeItem(at: staging)

        let listed = await host.handle(ControlRequest(command: .list))
        #expect(listed.creations?.first { $0.name == "Broken One" }?.error != nil)
        let again = await host.handle(ControlRequest(
            command: .create, create: .init(distribution: "", name: "broken one", template: template.name, start: false)
        ))
        #expect(again.ok == false)
        #expect(again.error?.contains("swiftvm delete 'Broken One'") == true)
        let cleared = await host.handle(ControlRequest(command: .delete, machine: "broken-one"))
        #expect(cleared.ok)
        #expect(!host.isNameTaken("Broken One"))

        // Nothing runs on the main actor until this test waits, so the creation hasn't got anywhere. Its
        // name is the SSH name of "Original", which is the machine that mustn't be deleted for it.
        let pending = host.create(TemplateCreateRequest(name: "Base", template: template))
        let cancelled = await host.handle(ControlRequest(command: .delete, machine: "base"))
        #expect(cancelled.ok)
        #expect(cancelled.note?.hasPrefix("Cancelled") == true)
        #expect(!host.isNameTaken("Base"))
        await pending.task?.value
        #expect(!host.library.machines.contains { $0.name == "Base" })
        #expect(host.library.machines.contains { $0.name == "Original" })
    }
}
