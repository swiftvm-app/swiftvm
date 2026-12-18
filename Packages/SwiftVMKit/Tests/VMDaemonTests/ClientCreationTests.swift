import Foundation
import Installers
import SwiftVMProtocol
import Testing
import VMCore
@testable import VMDaemon

extension ClientActionTests {
    @Test func linuxInstallerCreatesFromTheChosenDiscAndKeepsFailedRows() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let iso = directory.appending(path: "Linux.iso")
        try Data("disc".utf8).write(to: iso)
        let form = ControlRequest.CreateParameters(
            distribution: "linux", name: " Linux ", diskGigabytes: 8, installerPath: iso.path, compressed: true, start: false
        )
        let request = ControlRequest(command: .createFromForm, create: form)
        let staging = VMLibrary.stagingDirectory(in: host.library.machinesDirectory)
        try Data().write(to: staging)
        #expect(try await !send(request).ok)
        let failed = try #require(host.creations.first)
        #expect(failed.errorMessage != nil)
        #expect(try await send(.init(command: .nameAvailable, name: "linux")).nameAvailable == false)
        #expect(try await send(.init(command: .dismissCreation, creationID: failed.id)).ok)
        try FileManager.default.removeItem(at: staging)
        #expect(try await send(.init(command: .nameAvailable, name: "Linux")).nameAvailable == true)
        let reply = try await send(request)
        let id = try #require(reply.machines.first?.id)
        let vm = try #require(host.library.machine(id: id))
        #expect(vm.name == "Linux")
        #expect(vm.state == .stopped)
        #expect(vm.configuration.clipboard.isShared)
        #expect(vm.configuration.removableImages.first?.path == iso.path)
        #expect(vm.configuration.removableImages.first?.readOnly == true)
    }

    @Test func interactiveCreationDistinguishesARejectedFormFromAFailedInstallation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let iso = directory.appending(path: "Linux.iso")
        try Data("disc".utf8).write(to: iso)
        let form = ControlRequest.CreateParameters(
            distribution: "linux", name: "Linux", diskGigabytes: 8, installerPath: iso.path, start: false
        )
        let request = ControlRequest(command: .createFromForm, create: form, interactive: true)
        try Data().write(to: VMLibrary.stagingDirectory(in: host.library.machinesDirectory))
        let accepted = try await send(request)
        #expect(accepted.ok && accepted.machines.isEmpty)
        #expect(host.creations.first?.errorMessage != nil)
        // The name is held by the failed row. An attempt to reuse it fails before creation starts.
        #expect(try await !send(request).ok)
        #expect(host.creations.count == 1)
    }

    @Test func catalogDownloadsMustBeFromTheSelectedDistribution() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try await send(.init(command: .distributions))
        let system = try #require(catalog.distributions?.first { !$0.installers.isEmpty })
        let url = try #require(system.installers.first?.url)
        var form = ControlRequest.CreateParameters(distribution: system.id, name: "Installer", installerURL: url)
        guard case .download(let selected, let installer) = try form.linuxInstaller() else {
            Issue.record("Expected a catalog installer.")
            return
        }
        #expect(selected.id == system.id)
        #expect(installer.url.absoluteString == url)
        form.installerURL = "https://example.invalid/another.iso"
        #expect(try await !send(.init(command: .createFromForm, create: form)).ok)
        #expect(host.creations.isEmpty)
    }

    @Test func scriptCatalogReportsSkippedFilesAndKeepsPickedSource() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = try await send(.init(command: .makeScriptsDirectory))
        #expect(folder.scriptsDirectory == host.scriptsDirectory.path)
        let source = "# name: Work\n# restart: yes\ntrue\n"
        let saved = try await send(.init(command: .saveSetupScript, name: "work", scriptSource: source))
        #expect(saved.setupScripts?.first?.restartsWhenDone == true)
        let file = host.scriptsDirectory.appending(path: "work.sh")
        let picked = try await send(.init(command: .readSetupScript, location: file.path))
        let text = try #require(picked.scriptSource)
        let duplicate = try await send(.init(
            command: .readSetupScript, create: .init(distribution: "debian-13", scripts: ["work"]), location: file.path
        ))
        #expect(!duplicate.ok)
        try Data().write(to: file)
        let catalog = try await send(.init(command: .scriptCatalog))
        let skipped = try #require(catalog.scriptCatalog?.skipped.first)
        #expect(skipped.fileName == "work.sh")
        #expect(!skipped.reason.isEmpty)
        let system = try #require(DistributionCatalog.quickCreate.first)
        var form = ControlRequest.CreateParameters(
            distribution: system.id, memoryGigabytes: 2, diskGigabytes: 8, scripts: [file.path],
            scriptSources: [file.path: text]
        )
        #expect(try await send(.init(command: .validateSetup, create: form)).usesPreparedImage == false)
        form.scripts = [file.path, file.path]
        #expect(try await !send(.init(command: .validateSetup, create: form)).ok)
        form.scripts = ["work"]
        #expect(try await !send(.init(command: .validateSetup, create: form)).ok)
    }

    @Test func accountAndDiscChecksNeedNoInstallation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var form = ControlRequest.CreateParameters(
            distribution: "macos", user: "username", password: "password", fullName: "Test User", logsInAutomatically: false
        )
        let account = form.macAccount(user: "username", password: "password")
        #expect(account.fullName == "Test User")
        #expect(!account.logsInAutomatically)
        form.distribution = "windows"
        form.logsInAutomatically = nil
        #expect(try await send(.init(command: .validateAccount, create: form)).ok)
        form.password = ""
        #expect(try await !send(.init(command: .validateAccount, create: form)).ok)
        let file = directory.appending(path: "installer.iso")
        var image = Data(count: 16 * 2048 + 72)
        image.replaceSubrange((16 * 2048 + 1)..<(16 * 2048 + 6), with: "CD001".utf8)
        image.replaceSubrange((16 * 2048 + 40)..<(16 * 2048 + 44), with: "FRE_".utf8)
        try image.write(to: file)
        #expect(try await send(.init(command: .detectWindowsISO, location: file.path)).looksLikeWindows == true)
        #expect(try await !send(.init(command: .restoreImage, location: "relative.ipsw")).ok)
    }
}
