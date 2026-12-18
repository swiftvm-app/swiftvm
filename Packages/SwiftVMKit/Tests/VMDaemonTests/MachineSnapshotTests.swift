import Foundation
import SSHIntegration
import SwiftVMProtocol
import Testing
import VMControl
import VMCore
@testable import VMDaemon

@MainActor
@Suite struct MachineSnapshotTests {
    @Test func snapshotUsesTheVisibleMessageAndReachableAddress() throws {
        let directory = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appending(path: "SSH hosts")
        let host = try MachineHost(
            qemuInstallation: nil, guestAgentProgram: nil,
            ownership: LibraryOwnership(socketURL: directory.appending(path: "control.sock")), defaultsDomain: nil,
            sshWriter: SSHConfigWriter(generatedConfigURL: config, userConfigURL: directory.appending(path: ".ssh/config"))
        )
        let configuration = VMConfiguration(
            name: "Web", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 4 << 30, disks: [],
            networkInterfaces: [.init(ipv4Address: "192.168.230.10")],
            ssh: .init(alias: "web", user: "username", identityFile: "/private/test-key")
        )
        let bundle = try VMBundle.create(at: directory.appending(path: "Web.swiftvm"), configuration: configuration)
        let saved = try bundle.takeSnapshot(named: "Before setup", of: configuration)
        let machine = try VirtualMachine(bundle: bundle)
        machine.pendingProvisioning = GuestProvisioning(fullName: "Test User", userName: "username", password: "password")
        machine.notice = VMErrorInfo(title: "Setup", message: "Restart to finish.")
        machine.lastError = VMErrorInfo(title: "Couldn't start", message: "Disk missing.")
        host.observedAddresses[machine.id] = "192.168.230.99"

        let snapshot = host.snapshot(of: machine)
        #expect(snapshot.message == machine.lastError)
        #expect(snapshot.notice == machine.notice)
        #expect(snapshot.address == "192.168.230.10")
        #expect(snapshot.sshCommand == "ssh -F '\(config.path)' web")
        #expect(snapshot.snapshots.first?.id == saved.id)
        let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(!json.contains("test-key"))
        #expect(!json.contains("password"))
        #expect(machine.configuration.ssh.identityFile == configuration.ssh.identityFile)

        machine.dismissMessage()
        host.isSSHIncludeInstalled = true
        let dismissed = host.snapshot(of: machine)
        #expect(dismissed.lastError == nil)
        #expect(dismissed.message == machine.notice)
        #expect(dismissed.sshCommand == "ssh web")

        // An imported bundle can carry an alias that isn't safe as an SSH argument.
        for alias in ["two words", "-V"] {
            try machine.updateConfiguration { $0.ssh.alias = alias }
            #expect(host.snapshot(of: machine).sshCommand == nil)
        }
        try machine.updateConfiguration { $0.ssh.alias = "web" }

        // A shared-network reservation left on a bridged card can't be used to reach the guest.
        try machine.updateConfiguration { $0.networkInterfaces[0].bridgedInterfaceIdentifier = "en0" }
        let bridged = host.snapshot(of: machine)
        #expect(bridged.address == nil)
        #expect(bridged.sshCommand == nil)
    }
}
