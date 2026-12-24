import Foundation
import SSHIntegration
import SwiftVMProtocol
import Testing
import VMControl
import VMCore
@testable import VMDaemon

@MainActor
@Suite(.timeLimit(.minutes(1))) struct RunnerLeftoverTests {
    @Test func aNewDaemonDeletesOnlyTheMachinesThatAreMarked() async throws {
        let directory = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // What a daemon before this one had.
        let library = VMLibrary(rootDirectory: directory)
        func add(_ name: String, _ family: GuestFamily, isRunnerCopy: Bool) throws -> VMBundle {
            var configuration = VMConfiguration(name: name, os: GuestOS(family: family), cpuCount: 2, memorySize: 2 << 30, disks: [])
            configuration.isRunnerCopy = isRunnerCopy
            return try library.add(staged: VMBundle.create(at: library.makeStagingBundleURL(), configuration: configuration)).bundle
        }
        let linux = try add("swiftvm-linux-7f3a9c", .linux, isRunnerCopy: true)
        let windows = try add("swiftvm-windows-7f3a9c", .windows, isRunnerCopy: true)
        let namedAlike = try add("swiftvm-linux-7f3a9d", .linux, isRunnerCopy: false)
        let windowsNamedAlike = try add("swiftvm-windows-7f3a9d", .windows, isRunnerCopy: false)

        // A QEMU that is ending holds on to its machine for a moment.
        var claim: PackageOwnership? = try PackageOwnership(in: windows, configuration: windows.loadConfiguration())
        let host = try MachineHost(
            qemuInstallation: nil, guestAgentProgram: nil,
            ownership: LibraryOwnership(socketURL: directory.appending(path: "control.sock")), defaultsDomain: nil,
            sshWriter: SSHConfigWriter(generatedConfigURL: directory.appending(path: "ssh_config"),
                                       userConfigURL: directory.appending(path: ".ssh/config")),
            scriptsDirectory: directory.appending(path: "Scripts")
        )
        let exists = { (bundle: VMBundle) in FileManager.default.fileExists(atPath: bundle.url.path) }
        #expect(!exists(linux))
        // Any QEMU left running is ended first, which takes a turn of its own.
        try await Task.sleep(for: .milliseconds(50))
        #expect(claim != nil && exists(windows))
        claim = nil
        while exists(windows) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Set(host.library.machines.map { $0.name }) == ["swiftvm-linux-7f3a9d", "swiftvm-windows-7f3a9d"])
        #expect(exists(namedAlike) && exists(windowsNamedAlike))

        for machine in host.library.machines {
            #expect(throws: VMError.self) { try host.deleteRunnerCopy(machine) }
        }
        #expect(exists(namedAlike) && exists(windowsNamedAlike))
    }
}
