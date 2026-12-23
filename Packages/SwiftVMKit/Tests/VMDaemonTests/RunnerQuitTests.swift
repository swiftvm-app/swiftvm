import Foundation
import Installers
import SSHIntegration
import SwiftVMProtocol
import Testing
import VMControl
import VMCore
@testable import VMDaemon

/// Copies in a real host, on a backend that runs nothing.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct RunnerQuitTests {
    private let directory = URL(fileURLWithPath: "/tmp/swiftvm-\(UUID().uuidString)", isDirectory: true)
    private let host: MachineHost
    private let github = FakeGitHub()
    private let backend = ClientBackend()
    private let ends = Ends()

    @MainActor private final class Ends {
        var statuses: [Int32] = []
    }

    init() throws {
        host = try MachineHost(
            qemuInstallation: nil, guestAgentProgram: nil,
            ownership: LibraryOwnership(socketURL: directory.appending(path: "control.sock")), defaultsDomain: nil,
            sshWriter: SSHConfigWriter(generatedConfigURL: directory.appending(path: "ssh_config"),
                                       userConfigURL: directory.appending(path: ".ssh/config")),
            scriptsDirectory: directory.appending(path: "Scripts")
        )
        host.library.backendProvider = backend
        // The runner that GitHub offers is there already, so that nothing is downloaded.
        host.downloader = ImageDownloader(cacheDirectory: directory.appending(path: "Downloads"))
        let packages = directory.appending(path: "Downloads/GitHub Runner")
        try FileManager.default.createDirectory(at: packages, withIntermediateDirectories: true)
        try Data().write(to: packages.appending(path: "linux-arm64.tar.gz"))
        host.runners = RunnerService(machines: host, directory: directory, keychain: FakeKeychain().keychain) { [github] repository, _ in github.client(repository) }
    }

    private func machine(_ name: String, change: (inout VMConfiguration) -> Void = { _ in }) throws -> VirtualMachine {
        let disk = DiskConfiguration(fileName: "disk.img", capacity: 1 << 20, format: .raw)
        var configuration = VMConfiguration(
            name: name, os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [disk],
            networkInterfaces: [.init()], ssh: .init(alias: name.lowercased(), user: "username")
        )
        change(&configuration)
        let bundle = try VMBundle.create(at: host.library.makeStagingBundleURL(), configuration: configuration)
        try Data("disk".utf8).write(to: bundle.diskURL(for: disk))
        return try host.library.add(staged: bundle)
    }

    @Test func aCopyIsMarkedAndSharesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try machine("Original") {
            $0.sharedFolders = [SharedFolder(name: "Projects", path: "/tmp")]
            $0.clipboard.isShared = true
            $0.removableImages = [RemovableImage(path: "/tmp/disc.iso", readOnly: true)]
            $0.usb.autoConnect = [.init(vendorID: 1, productID: 2, name: "Key")]
            $0.audio.inputEnabled = true
        }
        try await host.templates.save(original, named: "CI")
        let id = try await host.makeRunnerCopy(of: "CI", named: "swiftvm-linux-7f3a9c")
        let copy = try #require(host.library.machine(id: id))
        let saved = try copy.bundle.loadConfiguration()
        #expect(saved.isRunnerCopy && saved.name == "swiftvm-linux-7f3a9c")
        #expect(saved.sharedFolders.isEmpty && !saved.clipboard.isShared && saved.removableImages.isEmpty)
        #expect(saved.usb.autoConnect.isEmpty && !saved.audio.inputEnabled)
        #expect(!original.configuration.isRunnerCopy)

        // Someone's own machine isn't even stopped.
        await original.start()
        await #expect(throws: VMError.self) { try await host.deleteRunnerCopy(original.id) }
        #expect(original.state == .running)
        await original.forceStop()
        try await host.deleteRunnerCopy(id)
        #expect(!FileManager.default.fileExists(atPath: copy.bundle.url.path))
        #expect(host.library.machines.map(\.id) == [original.id])
    }

    @Test func aCopyIsDeletedOnceQEMULetsGoOfIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try await host.templates.save(machine("Original"), named: "CI")
        let id = try await host.makeRunnerCopy(of: "CI", named: "swiftvm-linux-7f3a9c")
        let copy = try #require(host.library.machine(id: id))
        // What a QEMU that is still ending has of it.
        var claim: PackageOwnership? = try PackageOwnership(in: copy.bundle, configuration: copy.configuration)
        let deletion = Task { try await host.deleteRunnerCopy(id) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(claim != nil && host.library.machine(id: id) != nil)
        claim = nil
        try await deletion.value
        #expect(!FileManager.default.fileExists(atPath: copy.bundle.url.path))
    }

    @Test func aCopyThatWasRenamedStaysOnceQEMULetsGoOfIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try await host.templates.save(machine("Original"), named: "CI")
        let id = try await host.makeRunnerCopy(of: "CI", named: "swiftvm-linux-7f3a9c")
        let copy = try #require(host.library.machine(id: id))
        var claim: PackageOwnership? = try PackageOwnership(in: copy.bundle, configuration: copy.configuration)
        let kept = directory.appending(path: "Machines/Kept.swiftvm")
        try FileManager.default.moveItem(at: copy.bundle.url, to: kept)
        let deletion = Task { try await host.deleteRunnerCopy(id) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(claim != nil && host.library.machine(id: id) != nil)
        claim = nil
        await #expect(throws: RunnerProblem.self) { try await deletion.value }
        #expect(try !VMBundle(url: kept).loadConfiguration().isRunnerCopy)
        #expect(copy.bundle.url.path == kept.path && host.library.machine(id: id) === copy)
    }

    @Test func aTemplateThatCannotRunJobsIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try await host.templates.save(machine("Closed") { $0.automation.isAllowed = false }, named: "Closed")
        try await host.templates.save(machine("Open"), named: "Open")
        #expect(throws: VMError.self) { try host.checkRunnerTemplate("Gone", for: .linux) }
        #expect(throws: VMError.self) { try host.checkRunnerTemplate("Closed", for: .linux) }
        #expect(throws: VMError.self) { try host.checkRunnerTemplate("Open", for: .macOS) }
        #expect(try host.checkRunnerTemplate("open", for: .linux) == 1 << 30)
        try await host.checkRunnerDisk(of: "Open")
    }

    /// Starts serving, and waits for the copy that the queued job gets to be up.
    private func startCopy() async throws -> VirtualMachine {
        try await host.templates.save(machine("Original"), named: "CI")
        github.change { state in
            state.runs.append(.init(id: 1, event: "push", head: 1))
            state.jobs.append(.init(id: 1, run: 1, name: "build", labels: ["swiftvm-linux"]))
        }
        let repository = RunnerRepository(name: "owner/repo", templates: ["linux": "CI"])
        _ = host.runners.serve(RunnerRequest(repositories: [repository], token: FakeGitHub.token)) { [ends] in if let status = $0.ended { ends.statuses.append(status) } }
        while true {
            if let copy = host.library.machines.first(where: { $0.configuration.isRunnerCopy }), copy.state == .running { return copy }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aCopyThatIsRenamedDuringItsJobLosesItsPowerAndStays() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let copy = try await startCopy()
        let kept = directory.appending(path: "Machines/Kept.swiftvm")
        try FileManager.default.moveItem(at: copy.bundle.url, to: kept)
        host.library.load()
        // As long as it runs it is a job's, and ends with it.
        #expect(copy.configuration.isRunnerCopy && copy.state == .running)
        await #expect(throws: RunnerProblem.self) { try await host.deleteRunnerCopy(copy.id) }
        #expect(copy.state == .stopped && !copy.configuration.isRunnerCopy)
        #expect(try !VMBundle(url: kept).loadConfiguration().isRunnerCopy)
        #expect(host.library.machine(id: copy.id) === copy)
        host.library.allowsStarting = false
        await host.runners.shutDown()
    }

    @Test func quittingTheAppDeletesACopyAndSuspendsTheOthers() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let own = try machine("Own")
        await own.start()
        let copy = try await startCopy()
        var saves = 0
        backend.duringSave = { saves += 1 }
        // The command line has nobody to ask, so the jobs are ended there first.
        #expect(host.quitUnattended(cancellingCreations: true)?.contains("runner serve") == true)
        try await host.applyQuitDecision(.suspend)
        #expect(own.state == .suspended && saves == 1)
        #expect(!FileManager.default.fileExists(atPath: copy.bundle.url.path))
        // The daemon goes on, and so does the serving.
        #expect(host.runners.isServing && ends.statuses.isEmpty)
        host.library.allowsStarting = false
        await host.runners.shutDown()
    }

    @Test func aRepositoryInTheBackgroundKeepsTheDaemonFromExitingByItselfAndNotFromQuitting() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try await host.templates.save(machine("Original"), named: "CI")
        let idle = DaemonIdleMonitor(host: host)
        // An idle daemon would exit in five minutes, and the tests with it.
        defer { idle.connectionChanged(opened: true) }
        idle.observeHost()
        #expect(idle.deadline != nil)
        _ = try await host.runners.add(RunnerRepository(name: "owner/repo", templates: ["linux": "CI"]), token: FakeGitHub.token)
        while idle.deadline != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.hostSnapshot().runners?.repositories.map(\.settings.name) == ["owner/repo"])

        #expect(host.quitUnattended(cancellingCreations: false) == nil)
        host.cancelUnattendedQuit()
        github.change { state in
            state.runs.append(.init(id: 1))
            state.jobs.append(.init(id: 1, run: 1))
        }
        _ = try await host.runners.add(RunnerRepository(name: "owner/repo", templates: ["linux": "CI"]), token: FakeGitHub.token)
        while host.runners.copies.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.quitUnattended(cancellingCreations: false)?.contains("GitHub job") == true)

        _ = try await host.runners.remove("owner/repo")
        while idle.deadline == nil { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func aSignalDeletesACopyAndSuspendsTheOthers() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let own = try machine("Own")
        await own.start()
        let copy = try await startCopy()
        var saves = 0
        backend.duringSave = { saves += 1 }
        #expect(host.beginSignalShutdown(forceAt: .now() + 60))
        await host.stopMachinesForSignal(forceAt: .now() + 60, quitInProgress: false)
        #expect(own.state == .suspended && saves == 1)
        #expect(!FileManager.default.fileExists(atPath: copy.bundle.url.path))
        #expect(!host.runners.isServing && ends.statuses == [1])
    }
}
