import Foundation
import SwiftVMProtocol
import Testing

@Suite struct StateCodingTests {
    private let machineID = UUID(uuidString: "A1B2C3D4-2A67-4A5E-AE0C-D224D1CA923D")!
    private let creationID = UUID(uuidString: "86D0E22B-7EC9-432A-B26A-3BB270E486F8")!
    private let web = UUID(uuidString: "9B67C35A-49F1-436D-8554-0644CCBBB21C")!
    private let ssh = UUID(uuidString: "C730F4DE-B1EC-4A04-B094-55E9DAB05E74")!
    private let os = GuestOS(family: .linux, distribution: "debian", productName: "Debian 13")
    private let drive = USBDevice(id: 4_302_399_248, vendorID: 0x0781, productID: 0x5581, name: "Ultra", manufacturer: "SanDisk")
    private let growth = "This system grows into the new space by itself the next time it starts."

    private var configuration: VMConfiguration {
        VMConfiguration(
            id: machineID, name: "Web", os: os, cpuCount: 2, memorySize: 4 << 30,
            disks: [.init(
                id: UUID(uuidString: "464D0B4B-73DB-44F7-BB71-A6CEEB7B1FB2")!,
                fileName: "disk.img", capacity: 64 << 30, format: .raw
            )],
            networkInterfaces: [.init(
                id: UUID(uuidString: "55C77C14-192D-448F-9419-AFEE405B0FAD")!,
                macAddress: "02:1a:2b:3c:4d:5e", ipv4Address: "192.168.230.10",
                portForwards: [.init(id: web, hostPort: 8080, guestPort: 80), .init(id: ssh, hostPort: 2222, guestPort: 22)]
            )],
            usb: .init(autoConnect: [.init(device: drive)]), ssh: .init(alias: "web", user: "username"),
            installation: .init(attachesSeedImage: true), createdAt: Date(timeIntervalSinceReferenceDate: 800_000_000)
        )
    }

    private var machine: MachineSnapshot {
        let saved = VMSnapshot(
            id: UUID(uuidString: "CC773718-70C5-4199-84A3-7433D8D5303F")!, name: "Clean",
            createdAt: Date(timeIntervalSinceReferenceDate: 800_000_060), includesMemory: false, configuration: configuration
        )
        let error = VMErrorInfo(
            id: UUID(uuidString: "DDB09903-B776-447C-A5F1-424C94592D92")!,
            title: "Couldn't attach the image", message: "The file is missing."
        )
        return MachineSnapshot(
            id: machineID, bundlePath: "/Machines/Web.swiftvm", configuration: configuration, state: .running,
            activity: .savingTemplate, activityProgress: 0.25, snapshots: [saved],
            usage: .init(cpuPercent: 37.5, memoryBytes: 2 << 30), allocatedDiskSize: 5 << 30, diskGrowthNote: growth,
            setupTitle: "Setting up Web", setupActivity: "Installing nginx", address: "192.168.230.10", sshCommand: "ssh web",
            message: error, lastError: error, notice: nil, canSuspend: true, isRestartPending: false,
            hasDisplay: true, displaySize: .init(width: 1920, height: 1200, scale: 2), wantedDisplaySize: nil,
            hasStartingDisplaySize: true, startsAtDisplaySize: false, isDisplaySharp: true,
            offersGuestTools: false, isInstallingGuestTools: false, guestToolsActionTitle: "Reinstall Guest Tools",
            guestToolsVersion: "1.8", isLocked: false, offersLock: true, hasAgentMountedSharedFolders: false,
            canShowGuestWindows: false, usbDevices: [drive],
            portForwardStatuses: [web.uuidString: .listening, ssh.uuidString: .failed("Address already in use")]
        )
    }

    private var creation: CreationSnapshot {
        CreationSnapshot(
            id: creationID, name: "Web", os: os, status: "Preparing disk…", fraction: 0.75, errorMessage: nil, machineID: nil
        )
    }

    private func host(hasMachine: Bool) -> HostSnapshot {
        let template = VMTemplate(
            id: UUID(uuidString: "A7662FA9-B637-4FF3-8BD7-E75F40974A8F")!, name: "Base",
            createdAt: Date(timeIntervalSinceReferenceDate: 800_000_120), configuration: configuration
        )
        return HostSnapshot(
            settings: .init(downloadsDirectory: URL(fileURLWithPath: "/Downloads/"), deletesMachinesPermanently: false, prefersDXMT: false),
            machinesDirectory: URL(fileURLWithPath: "/Machines/"), defaultMachinesDirectory: URL(fileURLWithPath: "/Library/Machines/"),
            templatesDirectory: URL(fileURLWithPath: "/Templates/"), defaultTemplatesDirectory: URL(fileURLWithPath: "/Library/Templates/"),
            isTemplatesDirectoryMissing: false, defaultDownloadsDirectory: URL(fileURLWithPath: "/Caches/Downloads/"),
            isUsingDefaultDownloadsDirectory: false, isSSHIncludeInstalled: true, subnet: "192.168.230.0/24", hostAddress: "192.168.230.1",
            usb: .init(
                availability: .available, failure: nil, devices: [drive],
                holders: hasMachine ? [String(drive.id): machineID] : [:],
                rules: hasMachine ? [machineID.uuidString: configuration.usb.autoConnect] : [:]
            ),
            qemu: .init(isAvailable: true, canAccelerateGraphics: true, canAccelerateWindowsGraphics: true, canUseD3DMetal: true),
            windowsGraphics: .init(
                d3dMetal: URL(fileURLWithPath: "/Library/D3DMetal.framework/"), d3dMetalVersion: "3.0", hasRosetta: true, directXBackend: .d3dMetal
            ),
            isBridgingEntitled: true, bridgedInterfaces: [.init(identifier: "en0", name: "Wi-Fi")],
            isNestedVirtualizationSupported: true, isLinuxRosettaInstalled: true,
            cpuCount: 12, maximumGuestMemorySize: 28 << 30, maximumDiskGigabytes: 8192,
            recommendations: [
                .init(family: .macOS, cpuCount: 4, memorySize: 8 << 30, diskCapacity: 128 << 30, userName: "username"),
                .init(family: .linux, cpuCount: 4, memorySize: 8 << 30, diskCapacity: 64 << 30, userName: "username"),
                .init(family: .windows, cpuCount: 4, memorySize: 8 << 30, diskCapacity: 128 << 30, userName: "username"),
            ],
            generalError: nil, templateProblem: nil,
            unavailableMachines: [.init(
                url: URL(fileURLWithPath: "/Volumes/VM Disk/Build.swiftvm/"), name: "Build",
                reason: .diskNotConnected(volumeName: "VM Disk"), sshAlias: "build", ipv4Addresses: ["192.168.230.11"]
            )],
            templates: hasMachine ? [.init(template: template, url: URL(fileURLWithPath: "/Templates/Base.swiftvmtemplate/"), diskGrowthNote: growth)] : [],
            runners: hasMachine ? RunnerSnapshot(repositories: [.init(
                settings: RunnerRepository(name: "owner/repo", templates: ["linux": "Base"], workflows: [".github/workflows/ci.yml"]),
                jobs: [.init(name: "build", copy: "swiftvm-linux-7f3a9c", isRunning: true)], queuedJobs: 1,
                waiting: ["test: waits, because less than 30 GB is free on this Mac's disk"], problems: ["No template named “Base”."],
                heldBack: .init(
                    date: Date(timeIntervalSinceReferenceDate: 800_000_180), job: "stranger", reason: "it comes from a fork", option: "--allow-forks"
                )
            )], images: [.init(system: "linux", machine: "runner-linux-image", step: "Installing tools", problem: "It failed.")]) : nil
        )
    }

    @Test func snapshots() throws {
        try checkFixture("MachineSnapshot", machine)
        try checkFixture("ShutdownConfirmation", ShutdownConfirmation(
            id: UUID(uuidString: "41C619EA-1F48-42A5-969F-960FC44C896C")!, interactive: true
        ))
        try checkFixture("CreationSnapshot", creation)
        try checkFixture("HostSnapshot", host(hasMachine: true))
    }

    @Test func streamSkipsUnknownKindsAndIgnoresNewFields() throws {
        let url = try #require(Bundle.module.url(forResource: "StateStream", withExtension: "jsonl", subdirectory: "Fixtures"))
        let lines = try Data(contentsOf: url).split(separator: UInt8(ascii: "\n"))
        #expect(try lines.compactMap(StateEvent.read) == [.creationRemoved(creationID), .machineRemoved(machineID)])
        #expect(throws: DecodingError.self) { try StateEvent.read(Data(#"{"event":"machine"}"#.utf8)) }
    }

    @Test func stateEvents() throws {
        let completed = CreationSnapshot(
            id: creationID, name: "Web", os: os, status: "Preparing disk…", fraction: 1, errorMessage: nil, machineID: machineID
        )
        let events: [StateEvent] = [
            .snapshot(.init(machines: [], creations: [creation], host: host(hasMachine: false))),
            .creation(completed), .creationRemoved(creationID), .machine(machine), .host(host(hasMachine: true)),
            .openWindow(machineID), .appQuit(deadline: 12_000_000_000), .machineRemoved(machineID),
        ]
        try checkFixture("StateEvent", events)
    }

    @Test func progressTypesRoundTripAndClampFraction() throws {
        let tools = GuestToolsProgress(status: "Downloading drivers for Windows", fraction: 0.4)
        let transfer = FileTransferProgress(
            direction: .toGuest, itemCount: 1, completedItems: 0,
            itemName: "archive.zip", bytesTransferred: 1500, totalBytes: 1000
        )
        let decodedTools = try JSONDecoder().decode(GuestToolsProgress.self, from: JSONEncoder().encode(tools))
        let decodedTransfer = try JSONDecoder().decode(FileTransferProgress.self, from: JSONEncoder().encode(transfer))
        #expect(decodedTools == tools)
        #expect(decodedTransfer == transfer)
        #expect(decodedTransfer.fraction == 1.0)
        #expect(FileTransferProgress(direction: .fromGuest, itemCount: 2, bytesTransferred: 500).fraction == nil)
    }
}
