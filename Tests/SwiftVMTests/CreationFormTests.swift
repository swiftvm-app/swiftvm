import Foundation
import SwiftVMProtocol
import Testing
@testable import SwiftVM

@MainActor
@Suite struct CreationFormTests {
    private let defaults = HostSnapshot.Recommendation(
        family: .macOS, cpuCount: 4, memorySize: 8 << 30, diskCapacity: 64 << 30, userName: "username"
    )

    @Test func macCreationKeepsEditsAndMeetsTheChosenImagesRequirements() {
        var settings = MacMachineSettings(defaults: defaults)
        settings.cpuCount = 6
        settings.memoryGigabytes = 12
        settings.diskGigabytes = 256
        settings.userName = "builder"
        settings.fullName = "Build Account"
        settings.password = "build-password"
        settings.logsInAutomatically = false
        settings.installsSSHKey = false
        settings.location = URL(fileURLWithPath: "/tmp/custom-machines")
        let file = URL(filePath: "/tmp/install.ipsw")
        let image = ControlResponse.RestoreImage(
            os: .init(family: .macOS), majorVersion: 27, supportsProvisioning: true,
            minimumCPUCount: 8, minimumMemorySize: (16 << 30) + 1, isCached: false, downloadSize: nil
        )

        let request = settings.request(name: "Build Mac", image: image, file: file)
        #expect(request.cpuCount == 8)
        #expect(request.memoryGigabytes == 17)
        #expect(request.diskGigabytes == 256)
        #expect(request.location == settings.location?.path)
        #expect(request.password == "build-password")
        #expect(request.user == "builder")
        #expect(request.fullName == "Build Account")
        #expect(request.logsInAutomatically == false)
        #expect(request.installsSSHKey == false)
        #expect(request.restoreImagePath == file.path)
    }

    @Test func olderMacImagesStillUseTheGuestSetupAssistant() {
        let file = URL(filePath: "/tmp/older.ipsw")
        let image = ControlResponse.RestoreImage(
            os: .init(family: .macOS), majorVersion: 26, supportsProvisioning: false,
            minimumCPUCount: 4, minimumMemorySize: 8 << 30, isCached: false, downloadSize: nil
        )
        var settings = MacMachineSettings(defaults: defaults)
        settings.password = "password"
        let request = settings.request(name: "Older Mac", image: image, file: file)
        #expect(request.restoreImagePath == file.path)
        #expect(request.user == nil && request.password == nil && request.logsInAutomatically == nil)
        #expect(request.installsSSHKey == false)
    }

    @Test func templateCreationKeepsExactHardwareUntilItIsEdited() {
        let configuration = VMConfiguration(
            name: "Base", os: GuestOS(family: .linux), cpuCount: 3,
            memorySize: (4 << 30) + 512,
            disks: [DiskConfiguration(fileName: "disk.img", capacity: (64 << 30) + 512, format: .raw)]
        )
        let template = VMTemplate(name: "Base", configuration: configuration)
        var settings = TemplateMachineSettings(template: template)
        // Whole-GB controls must not round the template's existing hardware on creation.
        let untouched = settings.request(name: "Copy", template: template)
        #expect(untouched.template == template.id.uuidString)
        #expect(untouched.memoryGigabytes == nil)
        #expect(untouched.diskGigabytes == nil)

        settings.cpuCount = 6
        settings.memoryGigabytes = 12
        settings.diskGigabytes = 128
        settings.location = URL(fileURLWithPath: "/tmp/custom-machines")
        let advanced = settings.request(name: "Copy", template: template)
        #expect(advanced.cpuCount == 6)
        #expect(advanced.memoryGigabytes == 12)
        #expect(advanced.diskGigabytes == 128)
        #expect(advanced.location == settings.location?.path)
    }

    @Test func setupKeepsFileContentsAndTheSelectedOrder() {
        let file = URL(filePath: "/tmp/setup.sh")
        let first = SetupScriptChoice(script: .init(id: "setup", name: "Setup"), file: file, source: "true")
        let second = SetupScriptChoice(script: .init(id: "desktop", name: "Desktop"))
        var form = ControlRequest.CreateParameters(distribution: "debian")
        form.selectScripts([first, second])
        #expect(form.scripts == [file.path, "desktop"])
        #expect(form.scriptSources == [file.path: "true"])
    }
}
