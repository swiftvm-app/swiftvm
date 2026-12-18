import Foundation
import SwiftVMProtocol
import Testing
import VMControl
import VMCore
@testable import VMDaemon

@MainActor
@Suite struct TemplateCreationTests {
    @Test func concurrentCreationsKeepTheirSSHNamesAndUnfinishedOnesReleaseThem() async throws {
        let directory = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try MachineHost(
            qemuInstallation: nil, guestAgentProgram: nil,
            ownership: LibraryOwnership(socketURL: directory.appending(path: "control.sock")), defaultsDomain: nil
        )
        host.library.onChange = nil

        let disk = DiskConfiguration(fileName: "disk.img", capacity: 1 << 20, format: .raw)
        let configuration = VMConfiguration(
            name: "Original", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 4 << 30,
            disks: [disk], ssh: SSHConfiguration(alias: "base", identityFile: "/keys/base")
        )
        let bundle = try VMBundle.create(at: host.library.makeStagingBundleURL(), configuration: configuration)
        try Data("disk".utf8).write(to: bundle.diskURL(for: disk))
        let original = try host.library.add(staged: bundle)
        let template = try await host.templates.save(original, named: "Base")

        // The first name needs a suffix because the original holds "base"; the second already has it.
        let selection = try #require(host.hostSnapshot().templates.first?.template)
        #expect(selection.configuration.ssh.identityFile == nil)
        let first = host.create(TemplateCreateRequest(name: "Base", template: selection))
        let second = host.create(TemplateCreateRequest(name: "Base 2", template: template))
        await first.task?.value
        await second.task?.value
        try #require(first.errorMessage == nil)
        try #require(second.errorMessage == nil)
        let copies = host.library.machines.filter { $0.id != original.id }
        #expect(copies.count == 2)
        #expect(copies.allSatisfy { $0.configuration.ssh.identityFile == "/keys/base" })
        #expect(Set(host.library.machines.map(\.configuration.ssh.alias)).count == 3)

        // Once the copies are forgotten their aliases are free, not still reserved by their creation.
        for copy in copies {
            try host.library.remove(copy, movingToTrash: false)
        }
        #expect(host.uniqueAlias(for: "Base") == "base-2")

        // A file blocks the staging directory, so creation fails after choosing an alias.
        let staging = VMLibrary.stagingDirectory(in: host.library.machinesDirectory)
        try Data().write(to: staging)
        let failed = host.create(TemplateCreateRequest(name: "Retry", template: template))
        await failed.task?.value
        #expect(failed.errorMessage != nil)
        #expect(host.uniqueAlias(for: "Retry") == "retry")
        host.dismiss(failed)
        try FileManager.default.removeItem(at: staging)

        let cancelled = host.create(TemplateCreateRequest(name: "Retry", template: template))
        host.dismiss(cancelled)
        await cancelled.task?.value
        #expect(!host.library.machines.contains { $0.name == "Retry" })
        #expect(host.uniqueAlias(for: "Retry") == "retry")

        let retry = host.create(TemplateCreateRequest(name: "Retry", template: template))
        await retry.task?.value
        try #require(retry.errorMessage == nil)
        #expect(host.library.machines.first { $0.name == "Retry" }?.configuration.ssh.alias == "retry")
    }
}
