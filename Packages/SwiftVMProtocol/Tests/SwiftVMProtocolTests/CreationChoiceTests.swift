import Foundation
import SwiftVMProtocol
import Testing

@Suite struct CreationChoiceCodingTests {
    @Test func creationRequests() throws {
        let mac = ControlRequest.CreateParameters(
            distribution: "macos", name: "Mac", user: "username", password: "password",
            restoreImagePath: "/Images/Mac.ipsw", fullName: "Test User", logsInAutomatically: false
        )
        let linux = ControlRequest.CreateParameters(
            distribution: "arch", name: "Work", memoryGigabytes: 8, diskGigabytes: 64, user: "username",
            password: "password", scripts: ["omarchy", "/tmp/file.sh"], scriptSources: ["/tmp/file.sh": "true\n"]
        )
        let requests: [ControlRequest] = [
            .init(command: .createFromForm, create: .init(distribution: "linux", name: "Linux", installerPath: "/tmp/linux.iso", start: false)),
            .init(command: .createFromForm, create: .init(distribution: "ubuntu-26.04", name: "Ubuntu", installerURL: "https://example.org/ubuntu.iso")),
            .init(command: .createFromForm, create: .init(
                distribution: "windows", name: "Windows", user: "username", password: "password", installerPath: "/tmp/win.iso",
                fullName: "Test User", windowsDisplay: .init(width: 2560, height: 1600, scale: 2)
            )),
            .init(command: .createFromForm, create: mac),
            .init(command: .createFromForm, create: linux),
            .init(command: .createFromForm, create: .init(distribution: "", name: "New", template: "Base")),
            .init(command: .distributions),
            .init(command: .scriptCatalog),
            .init(command: .readSetupScript, location: "/tmp/file.sh"),
            .init(command: .readSetupScript, create: .init(distribution: "arch", scripts: ["omarchy"]), location: "/tmp/file.sh"),
            .init(command: .saveSetupScript, name: "test", scriptSource: "true\n"),
            .init(command: .makeScriptsDirectory),
            .init(command: .validateSetup, create: linux),
            .init(command: .restoreImage),
            .init(command: .restoreImage, location: "/Images/Mac.ipsw"),
            .init(command: .detectWindowsISO, location: "/tmp/win.iso"),
            .init(command: .inspectWindowsISO, location: "/tmp/win.iso"),
            .init(command: .nameAvailable, name: "Work"),
            .init(command: .validateAccount, create: mac),
        ]
        try checkFixture("CreationRequests", requests)
    }

    @Test func creationReplies() throws {
        var distributions = ControlResponse(ok: true)
        distributions.distributions = [.init(
            id: "ubuntu-26.04", distribution: "ubuntu", name: "Ubuntu", summary: "LTS", hasCloudImage: true,
            installers: [.init(name: "Server", url: "https://example.org/ubuntu.iso")]
        )]
        var script = SetupScriptSummary(id: "test", name: "Test", isBuiltIn: false)
        script.isDesktop = false
        script.requiresPassword = false
        script.restartsWhenDone = true
        script.recommendsGraphicsAcceleration = false
        let saved = ControlResponse(ok: true, setupScripts: [script])
        var read = saved
        read.scriptSource = "# restart: yes\ntrue\n"
        var directory = ControlResponse(ok: true)
        directory.scriptsDirectory = "/Scripts"
        var catalog = directory
        catalog.setupScripts = [script]
        catalog.scriptCatalog = .init(
            skipped: [.init(fileName: "bad.sh", reason: "Empty file.")], newScriptTemplate: "#!/bin/sh\n", maximumPerMachine: 8
        )
        var setup = ControlResponse(ok: true)
        setup.usesPreparedImage = true
        var image = ControlResponse(ok: true)
        image.restoreImage = .init(
            os: .init(family: .macOS, productName: "macOS 27.0", build: "26A434"), majorVersion: 27,
            supportsProvisioning: true, minimumCPUCount: 2, minimumMemorySize: 4 << 30, isCached: false, downloadSize: 16 << 30,
            minimumProvisioningVersion: 27
        )
        var detected = ControlResponse(ok: true)
        detected.looksLikeWindows = true
        var inspected = ControlResponse(ok: true)
        inspected.windowsLanguage = "en-US"
        var name = ControlResponse(ok: true)
        name.nameAvailable = false
        let machine = MachineSummary(
            id: UUID(uuidString: "7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11")!, name: "Linux", state: "stopped",
            system: "Linux", family: "linux", address: nil, sshAlias: "linux", cpuCount: 2, memorySize: 2 << 30,
            diskAllocated: 4096, diskCapacity: 8 << 30
        )
        try checkFixture("CreationReplies", [
            distributions, catalog, read, saved, directory, setup, image, detected, inspected, name,
            ControlResponse(ok: true, machines: [machine]), ControlResponse(ok: true), .failure("Enter a password."),
        ])
    }
}
