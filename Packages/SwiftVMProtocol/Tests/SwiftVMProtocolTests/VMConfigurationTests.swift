import Foundation
import SwiftVMProtocol
import Testing

@Suite struct VMConfigurationTests {
    private func sample() -> VMConfiguration {
        VMConfiguration(
            name: "Ubuntu 26.04", os: GuestOS(family: .linux), cpuCount: 4, memorySize: 8 << 30, disks: [],
            networkInterfaces: [NetworkInterfaceConfiguration(macAddress: "02:11:22:33:44:55", ipv4Address: "192.168.230.10")]
        )
    }

    @Test func decodesMinimalDocumentWithDefaults() throws {
        let json = """
        {"id":"7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11","name":"Mini","os":{"family":"windows"},"cpuCount":2,"memorySize":4294967296}
        """
        let configuration = try JSONDecoder().decode(VMConfiguration.self, from: Data(json.utf8))
        #expect(configuration.schemaVersion == 1)
        #expect(configuration.engine == .qemu)
        #expect(configuration.disks.isEmpty)
        #expect(configuration.audio.outputEnabled)
        #expect(!configuration.boot.secureBoot)
        // What came later has its defaults in bundles that were written before it.
        #expect(configuration.clipboard.isShared)
        #expect(!configuration.installation.hasHostTimeZone)
    }

    @Test func aDisplayFromBeforeGraphicsAccelerationDrawsAsItDid() throws {
        let json = #"{"widthInPixels":1920,"heightInPixels":1200,"pixelsPerInch":144,"automaticallyResizes":false}"#
        let display = try JSONDecoder().decode(DisplayConfiguration.self, from: Data(json.utf8))
        #expect(!display.acceleratesGraphics)
        #expect(!display.automaticallyResizes)
        var accelerated = display
        accelerated.acceleratesGraphics = true
        #expect(try JSONDecoder().decode(DisplayConfiguration.self, from: JSONEncoder().encode(accelerated)).acceleratesGraphics)
    }

    @Test func bootSettingsFromBeforeNestedVirtualizationKeepItOff() throws {
        let json = #"{"secureBoot":true,"rosetta":true}"#
        let boot = try JSONDecoder().decode(BootConfiguration.self, from: Data(json.utf8))
        #expect(boot.secureBoot && boot.rosetta)
        #expect(!boot.nestedVirtualization)
        // A Windows machine made before it had a TPM gets one.
        #expect(boot.tpm)
        #expect(try !JSONDecoder().decode(BootConfiguration.self, from: JSONEncoder().encode(BootConfiguration(tpm: false))).tpm)
        let nested = BootConfiguration(nestedVirtualization: true)
        #expect(try JSONDecoder().decode(BootConfiguration.self, from: JSONEncoder().encode(nested)).nestedVirtualization)
    }

    @Test func remembersWhatWasDecidedAboutTheClipboardAndTheTimeZone() throws {
        var configuration = sample()
        configuration.clipboard.isShared = false
        configuration.installation.hasHostTimeZone = true
        let decoded = try JSONDecoder().decode(VMConfiguration.self, from: JSONEncoder().encode(configuration))
        #expect(!decoded.clipboard.isShared)
        #expect(decoded.installation.hasHostTimeZone)
        // A copy of a machine is in the same place as the original, and shares what it shared.
        let copy = configuration.duplicated(name: "Copy", sshAlias: "copy")
        #expect(copy.installation.hasHostTimeZone)
        #expect(!copy.clipboard.isShared)
    }

    @Test func rejectsNewerSchema() {
        let json = """
        {"schemaVersion":99,"id":"7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11","name":"Future","os":{"family":"linux"},"cpuCount":2,"memorySize":4294967296}
        """
        #expect(throws: VMConfigurationError.unsupportedSchemaVersion(99)) {
            try JSONDecoder().decode(VMConfiguration.self, from: Data(json.utf8))
        }
    }

    @Test func copiesAndSnapshotsKeepTheHostBridgeButGiveCopiesTheirOwnMAC() throws {
        var configuration = sample()
        let old = VMSnapshot(name: "Before bridging", includesMemory: false, configuration: configuration)
        configuration.networkInterfaces[0].bridgedInterfaceIdentifier = "en7"
        configuration.networkInterfaces[0].ipv4Address = nil
        let saved = try JSONDecoder().decode(VMConfiguration.self, from: JSONEncoder().encode(configuration))
        let copy = saved.duplicated(name: "Copy", sshAlias: "copy")
        #expect(copy.networkInterfaces[0].bridgedInterfaceIdentifier == "en7")
        #expect(copy.networkInterfaces[0].macAddress != configuration.networkInterfaces[0].macAddress)
        #expect(copy.networkInterfaces[0].ipv4Address == nil)
        #expect(saved.reverted(to: old).networkInterfaces == saved.networkInterfaces)
    }

    @Test func onlyTheMachineMadeForARunnerIsMarkedForDeletion() throws {
        let old = Data(#"{"id":"7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11","name":"swiftvm-linux-7f3a9c","os":{"family":"linux"},"cpuCount":2,"memorySize":4294967296}"#.utf8)
        #expect(try !JSONDecoder().decode(VMConfiguration.self, from: old).isRunnerCopy)

        var runner = sample()
        runner.isRunnerCopy = true
        let saved = try JSONDecoder().decode(VMConfiguration.self, from: JSONEncoder().encode(runner))
        #expect(saved.isRunnerCopy)
        // What someone makes of it is an ordinary machine, also after going back to a snapshot it brought along.
        let clone = saved.duplicated(name: "Mine", sshAlias: "mine")
        #expect(!clone.isRunnerCopy)
        #expect(!clone.reverted(to: VMSnapshot(name: "Before", includesMemory: false, configuration: saved)).isRunnerCopy)
    }

    @Test func knowsWhichGuestsMountSharedFoldersThemselves() {
        var linux = sample()
        #expect(!linux.mountsSharedFoldersAutomatically)
        linux.installation.attachesSeedImage = true
        #expect(linux.mountsSharedFoldersAutomatically)
        // On QEMU the agent mounts a device for each folder instead.
        linux.engine = .qemu
        #expect(!linux.mountsSharedFoldersAutomatically)
        var mac = sample()
        mac.os = GuestOS(family: .macOS)
        #expect(mac.mountsSharedFoldersAutomatically)
    }

    @Test func summarizesGuestOS() {
        #expect(GuestOS(family: .macOS, productName: "macOS 27.0.1", build: "26A434").summary == "macOS 27.0.1 (26A434)")
        #expect(GuestOS(family: .linux).summary == "Linux")
    }

    @Test func macOSGuestsAskBeforeShuttingDown() {
        let mac = VMConfiguration(name: "Mac", os: GuestOS(family: .macOS), cpuCount: 4, memorySize: 8 << 30, disks: [])
        let linux = VMConfiguration(name: "Linux", os: GuestOS(family: .linux), cpuCount: 2, memorySize: 4 << 30, disks: [])
        #expect(mac.asksBeforeShuttingDown)
        #expect(!linux.asksBeforeShuttingDown)
    }

    @Test func discImagesAreAlwaysReadOnly() {
        #expect(RemovableImage(url: URL(fileURLWithPath: "/tmp/Ubuntu.ISO")).readOnly)
        #expect(!RemovableImage(url: URL(fileURLWithPath: "/tmp/data.img")).readOnly)
        #expect(RemovableImage(url: URL(fileURLWithPath: "/tmp/data.img"), readOnly: true).readOnly)
        #expect(RemovableImage(url: URL(fileURLWithPath: "/tmp/a/../data.img")).path == "/tmp/data.img")
    }

    @Test func aCopyIsAMachineOfItsOwn() {
        var original = VMConfiguration(
            name: "Web", os: GuestOS(family: .linux), cpuCount: 4, memorySize: 8 << 30,
            disks: [DiskConfiguration(fileName: "disk.img", capacity: 64 << 30, format: .raw)],
            removableImages: [
                RemovableImage(path: "/tmp/installer.iso", readOnly: true),
                RemovableImage(path: "/tmp/data.img", readOnly: false),
            ],
            networkInterfaces: [NetworkInterfaceConfiguration(
                macAddress: "02:00:00:00:00:01", ipv4Address: "192.168.230.10",
                portForwards: [PortForward(hostPort: 8080, guestPort: 80)]
            )],
            sharedFolders: [SharedFolder(name: "Projects", path: "/tmp/projects")],
            ssh: SSHConfiguration(alias: "web", user: "me", identityFile: "/Users/me/.ssh/id_ed25519"),
            installation: InstallationConfiguration(attachesSeedImage: true, isProvisioned: true)
        )
        original.createdAt = Date(timeIntervalSince1970: 0)

        let copy = original.duplicated(name: "Web copy", sshAlias: "web-copy")
        #expect(copy.id != original.id)
        #expect(copy.name == "Web copy")
        #expect(copy.ssh == SSHConfiguration(alias: "web-copy", user: "me", identityFile: "/Users/me/.ssh/id_ed25519"))
        #expect(copy.createdAt > original.createdAt)
        // Same hardware and disks.
        #expect(copy.cpuCount == 4)
        #expect(copy.disks == original.disks)
        #expect(copy.sharedFolders == original.sharedFolders)
        #expect(copy.installation == original.installation)
        // A network card of its own, with nothing that belongs to the original's.
        #expect(copy.networkInterfaces.count == 1)
        #expect(copy.networkInterfaces[0].macAddress != "02:00:00:00:00:01")
        #expect(copy.networkInterfaces[0].ipv4Address == nil)
        #expect(copy.networkInterfaces[0].portForwards.isEmpty)
        // Only drives that two machines can safely have plugged in at once.
        #expect(copy.removableImages.map(\.path) == ["/tmp/installer.iso"])
        #expect(copy.removableImages[0].id != original.removableImages[0].id)
    }
}

@Suite struct ConfigurationMigrationTests {
    @Test func theInstallerDiscOfOlderMachinesBecomesADrive() throws {
        let json = """
        {"id":"7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11","name":"Old","os":{"family":"linux"},"cpuCount":2,"memorySize":4294967296,
         "installation":{"attachesSeedImage":false,"installMediaPath":"/tmp/ubuntu.iso","isProvisioned":false}}
        """
        let first = try JSONDecoder().decode(VMConfiguration.self, from: Data(json.utf8))
        #expect(first.removableImages.map(\.path) == ["/tmp/ubuntu.iso"])
        #expect(first.removableImages[0].readOnly)
        // A suspended guest looks for the drive by its identifier, so reading the file twice must agree.
        let second = try JSONDecoder().decode(VMConfiguration.self, from: Data(json.utf8))
        #expect(first.removableImages == second.removableImages)

        // Once ejected and saved, the disc doesn't come back.
        var ejected = first
        ejected.removableImages = []
        let saved = try JSONEncoder().encode(ejected)
        #expect(try JSONDecoder().decode(VMConfiguration.self, from: saved).removableImages.isEmpty)
    }

    @Test func forwardedPortsOfOlderMachinesStayPrivate() throws {
        // Written before a forward could be opened to other devices.
        let json = #"{"id":"0D501723-ECC6-4BC6-B65F-0D9A49C3F7BC","transport":"udp","hostPort":5353,"guestPort":53}"#
        let forward = try JSONDecoder().decode(PortForward.self, from: Data(json.utf8))
        #expect(forward == PortForward(
            id: UUID(uuidString: "0D501723-ECC6-4BC6-B65F-0D9A49C3F7BC")!, transport: .udp, hostPort: 5353, guestPort: 53
        ))
        #expect(!forward.allowsOtherDevices)
        #expect(forward.summary == "5353 → 53 (UDP)")
        #expect(PortForward(hostPort: 8080, guestPort: 80).summary == "8080 → 80")
    }

    @Test func newSettingsHaveDefaultsInOlderMachines() throws {
        let json = """
        {"id":"7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11","name":"Old","os":{"family":"macOS"},"cpuCount":2,"memorySize":4294967296,
         "installation":{"attachesSeedImage":false,"isProvisioned":true}}
        """
        let configuration = try JSONDecoder().decode(VMConfiguration.self, from: Data(json.utf8))
        #expect(configuration.removableImages.isEmpty)
        #expect(configuration.keyboard.capturesSystemKeys)
        #expect(configuration.installation.isProvisioned)
    }

    @Test func olderAcceleratedLinuxGuestsNeedConsentBeforeSharing() throws {
        for (family, engine) in [("linux", "qemu"), ("linux", "virtualization"), ("windows", "qemu"), ("macOS", "virtualization")] {
            let json = """
            {"id":"7B0C8D56-3A8E-4B43-9C0E-0C5E7B2B8A11","name":"Before sharing",
             "os":{"family":"\(family)"},"engine":"\(engine)","cpuCount":2,"memorySize":2147483648,
             "clipboard":{"isShared":true}}
            """
            var configuration = try JSONDecoder().decode(VMConfiguration.self, from: Data(json.utf8))
            #expect(configuration.clipboard.isShared == (family != "linux" || engine != "qemu"))
            configuration.clipboard.isShared = true
            let saved = try JSONEncoder().encode(configuration)
            #expect(try JSONDecoder().decode(VMConfiguration.self, from: saved).clipboard.isShared)
        }
    }
}

@Suite struct MACAddressTests {
    @Test func parsesAndFormats() {
        #expect(MACAddress("02:1a:2b:3c:4d:5e")?.description == "02:1a:2b:3c:4d:5e")
        // Lease files strip leading zeros.
        #expect(MACAddress("2:1a:2b:3:4d:5e")?.description == "02:1a:2b:03:4d:5e")
        #expect(MACAddress("02:1a:2b:3c:4d") == nil)
        #expect(MACAddress("zz:1a:2b:3c:4d:5e") == nil)
    }

    @Test func randomAddressesAreLocalUnicast() {
        for _ in 0..<50 {
            let address = MACAddress.random()
            #expect(address.octets[0] & 0x02 == 0x02)
            #expect(address.octets[0] & 0x01 == 0)
        }
    }
}
