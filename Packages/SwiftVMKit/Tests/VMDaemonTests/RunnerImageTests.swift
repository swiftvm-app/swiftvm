import Foundation
import SSHIntegration
import SwiftVMProtocol
import Testing
import VMControl
import VMCore
@testable import VMDaemon

@MainActor
@Suite(.timeLimit(.minutes(1))) struct RunnerImageTests {
    private let directory = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
    private let host: MachineHost

    init() throws {
        host = try MachineHost(
            qemuInstallation: nil, guestAgentProgram: nil,
            ownership: LibraryOwnership(socketURL: directory.appending(path: "control.sock")), defaultsDomain: nil,
            sshWriter: SSHConfigWriter(generatedConfigURL: directory.appending(path: "ssh_config"), userConfigURL: directory.appending(path: ".ssh/config")),
            scriptsDirectory: directory.appending(path: "Scripts")
        )
        host.library.onChange = nil
        // Nothing of a test ends up in the Trash.
        try host.settings.setDeletesMachinesPermanently(true)
    }

    private func machine(_ name: String, hasDisk: Bool = true) throws -> VirtualMachine {
        let disk = DiskConfiguration(fileName: "disk.img", capacity: 1 << 20, format: .raw)
        let configuration = VMConfiguration(name: name, os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [disk])
        let bundle = try VMBundle.create(at: host.library.makeStagingBundleURL(), configuration: configuration)
        if hasDisk { try Data("disk".utf8).write(to: bundle.diskURL(for: disk)) }
        return try host.library.add(staged: bundle)
    }

    /// Builds an image and waits until that is over. Returns what went wrong.
    private func build(replaces: Bool, prepare: @escaping RunnerImages.Prepare) async throws -> String? {
        try await build(with: RunnerImages(host: host, prepare: prepare), replaces: replaces)
    }

    private func build(with images: RunnerImages, replaces: Bool) async throws -> String? {
        try images.build(RunnerImageRequest(system: "linux", replaces: replaces))
        while let image = images.shown.first {
            if let problem = image.problem { return problem }
            try await Task.sleep(for: .milliseconds(2))
        }
        return nil
    }

    @Test func anImageThatFailsKeepsTheOldOneAndItsMachine() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try await host.templates.save(machine("Own"), named: "runner-linux")
        let images = RunnerImages(host: host) { [self] _, _, name, _ in
            _ = try machine(name)
            throw RunnerProblem("the script failed")
        }
        let failed = try await build(with: images, replaces: true)
        #expect(failed?.contains("runner-linux-image") == true)
        #expect(host.templates.templates.map(\.id) == [old.id])
        let left = try #require(host.library.machines.first { $0.name == "runner-linux-image" })
        // What is left may be someone's by now, and isn't built over.
        await #expect(throws: RunnerProblem.self) { try await build(replaces: true) { _, _, _, _ in throw CancellationError() } }
        try host.library.remove(left, movingToTrash: false)
        #expect(images.shown.isEmpty)

        let unsaved = try await build(replaces: true) { [self] _, _, name, _ in try machine(name, hasDisk: false) }
        #expect(unsaved != nil)
        #expect(host.templates.templates.map(\.id) == [old.id])
        #expect(host.templates.templates.map(\.name) == ["runner-linux"])
    }

    @Test func aNewImageTakesThePlaceOfTheOldOneOnlyWhenAsked() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try await host.templates.save(machine("Own"), named: "runner-linux")
        await #expect(throws: RunnerProblem.self) { try await build(replaces: false) { _, _, _, _ in throw CancellationError() } }
        let problem = try await build(replaces: true) { [self] _, _, name, _ in try machine(name) }
        #expect(problem == nil)
        #expect(host.templates.templates.map(\.name) == ["runner-linux"] && host.templates.templates.map(\.id) != [old.id])
        #expect(host.library.machines.map(\.name) == ["Own"])
    }

    @Test func aNewImageHasTheNameBeforeTheOldOneGoes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try await host.templates.save(machine("Own"), named: "runner-linux")
        // A copy that is being made keeps the old one from being deleted.
        let building = try await host.templates.whileUsing(old) {
            let building = Task { try await build(replaces: true) { [self] _, _, name, _ in try machine(name) } }
            while host.templates.templates.first(where: { $0.name == "runner-linux" })?.id == old.id {
                try await Task.sleep(for: .milliseconds(2))
            }
            return building
        }
        #expect(try await building.value == nil)
        #expect(host.templates.templates.map(\.name) == ["runner-linux"])
    }

    /// Someone gives the old one another name, while the new one is saved or while the old one is in use.
    @Test(arguments: [false, true]) func aTemplateThatIsRenamedDuringTheBuildIsKept(whileInUse: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try await host.templates.save(machine("Own"), named: "runner-linux")
        let images = RunnerImages(host: host) { [self] _, _, name, _ in try machine(name) }
        try await host.templates.whileUsing(old) {
            try images.build(RunnerImageRequest(system: "linux", replaces: true))
            if whileInUse {
                while host.templates.templates.contains(where: { $0.id == old.id && $0.name == "runner-linux" }) { await Task.yield() }
            } else {
                while images.shown.first?.step != "Saving the template" { await Task.yield() }
            }
            try host.templates.rename(old, to: "Kept")
        }
        while !images.shown.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(host.templates.templates.map(\.name).sorted() == ["Kept", "runner-linux"])
        #expect(host.templates.templates.first { $0.name == "Kept" }?.id == old.id)
    }
}
