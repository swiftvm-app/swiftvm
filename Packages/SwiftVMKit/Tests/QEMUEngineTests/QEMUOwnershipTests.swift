import Darwin
import Foundation
import SwiftVMProtocol
import Testing
import VMCore
@testable import QEMUEngine

@Suite struct QEMUOwnershipTests {
    @Test @MainActor func startupCleanupOnlyClaimsPackagesWithALeftoverMarker() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-cleanup-ownership-\(UUID()).swiftvm")
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = VMConfiguration(name: "Box", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [])
        let bundle = try VMBundle.create(at: directory, configuration: configuration)
        let owner = try PackageOwnership(in: bundle, configuration: configuration)
        try await QEMUBackend.endLeftover(of: configuration, in: bundle)
        try Data("123\n".utf8).write(to: directory.appending(path: "qemu.pid"))
        await #expect(throws: PackageOwnership.Problem.inUse) {
            try await QEMUBackend.endLeftover(of: configuration, in: bundle)
        }
        withExtendedLifetime(owner) {}
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    @MainActor func onlyARunnersCopyIsEndedWhileItsQEMUHasTheClaim(isRunnerCopy: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-leftover-\(UUID()).swiftvm")
        let program = FileManager.default.temporaryDirectory.appending(path: "swiftvm-leftover-\(UUID())/qemu-system-aarch64")
        defer { for made in [directory, program.deletingLastPathComponent()] { try? FileManager.default.removeItem(at: made) } }
        var configuration = VMConfiguration(name: "Box", os: GuestOS(family: .windows), cpuCount: 2, memorySize: 1 << 30, disks: [])
        configuration.isRunnerCopy = isRunnerCopy
        let bundle = try VMBundle.create(at: directory, configuration: configuration)
        try FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: program, withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
        var ends: [Int32] = [0, 0]
        try #require(pipe(&ends) == 0)
        defer { for end in ends { close(end) } }
        for end in ends { try #require(fcntl(end, F_SETFD, FD_CLOEXEC | FD_CLOFORK) == 0) }
        // It goes by the name and the machine of a QEMU, and has the claim once everyone else let go of it.
        var owner: PackageOwnership? = try PackageOwnership(in: bundle, configuration: configuration)
        let descriptor = try #require(owner).duplicateDescriptor()
        let process = try QEMUProcess.launch(
            program: program, arguments: ["-c", "read value <&3", "sh", "-uuid", configuration.id.uuidString], descriptors: [ends[0], descriptor],
            log: bundle.logsDirectory.appending(path: "leftover.log"), pidFile: directory.appending(path: "qemu.pid")
        )
        defer { if !process.hasExited { process.forceKill() } }
        close(descriptor)
        owner = nil
        if isRunnerCopy {
            try await QEMUBackend.endLeftover(of: configuration, in: bundle)
            #expect(await process.waitForExit(timeout: .seconds(5)))
        } else {
            await #expect(throws: PackageOwnership.Problem.inUse) { try await QEMUBackend.endLeftover(of: configuration, in: bundle) }
            #expect(!process.hasExited)
        }
    }

    @Test @MainActor func restoringWithATPMRequiresItsSavedKeysBeforeLaunching() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-tpm-\(UUID()).swiftvm")
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = VMConfiguration(name: "Box", os: GuestOS(family: .windows), cpuCount: 2, memorySize: 1 << 30, disks: [])
        let bundle = try VMBundle.create(at: directory, configuration: configuration)
        try Data("firmware".utf8).write(to: bundle.efiVariableStoreURL)
        try Data(count: SavedStateHeader.size).write(to: bundle.savedStateURL)
        try SavedStateHeader(usbPorts: [:], hasTPM: true).write(into: bundle.savedStateURL)
        let owner = try PackageOwnership(in: bundle, configuration: configuration)
        let installation = QEMUInstallation(program: directory.appending(path: "missing"), dataDirectory: directory)
        let console = SerialConsole()
        defer { console.disconnect() }
        let backend = try QEMUBackend(
            configuration: configuration, bundle: bundle, ownership: owner, installation: installation, adapter: .framebuffer,
            network: nil, console: console.connect(), pressesKeyToBootInstaller: false, resetUSBDevice: { _ in }
        )
        await #expect(throws: POSIXError(.ENOENT)) { try await backend.start(options: .init(savedState: bundle.savedStateURL)) }
        #expect(try SavedStateHeader.read(from: bundle.savedStateURL).hasTPM)
    }

    @Test(.timeLimit(.minutes(1))) func launcherHandsOwnershipToAChildUntilItsActualExit() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "swiftvm-spawn-ownership-\(UUID()).swiftvm")
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = VMConfiguration(name: "Box", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 1 << 30, disks: [])
        let bundle = try VMBundle.create(at: directory, configuration: configuration)
        var owner: PackageOwnership? = try PackageOwnership(in: bundle, configuration: configuration)
        let descriptor = try #require(owner).duplicateDescriptor()
        #expect(fcntl(descriptor, F_GETFD) & FD_CLOFORK != 0)
        var ends: [Int32] = [0, 0]
        try #require(pipe(&ends) == 0)
        defer { for end in ends where end >= 0 { close(end) } }
        for end in ends { try #require(fcntl(end, F_SETFD, FD_CLOEXEC | FD_CLOFORK) == 0) }
        // The child holds the lock on descriptor 4 until the pipe on 3 reaches EOF. This lets
        // us close every copy in the controller before the child exits.
        let process = try QEMUProcess.launch(
            program: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "read value <&3"], descriptors: [ends[0], descriptor],
            log: bundle.logsDirectory.appending(path: "handoff.log"), pidFile: directory.appending(path: "handoff.pid")
        )
        defer { if !process.hasExited { process.forceKill() } }
        close(descriptor)
        owner = nil
        try #require(!process.hasExited)
        #expect(throws: PackageOwnership.Problem.inUse) { try PackageOwnership(in: bundle, configuration: configuration) }
        close(ends[1])
        ends[1] = -1
        try #require(await process.waitForExit(timeout: .seconds(5)))
        let next = try PackageOwnership(in: bundle, configuration: configuration)
        withExtendedLifetime(next) {}
    }
}
