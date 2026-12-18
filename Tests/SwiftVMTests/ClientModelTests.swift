import Foundation
import SwiftVMProtocol
import Testing
@testable import SwiftVM

@MainActor
@Suite struct ClientModelTests {
    private let linux = GuestOS(family: .linux)

    private func machine(_ name: String, id: UUID = UUID()) -> MachineSnapshot {
        MachineSnapshot(
            id: id, bundlePath: "/Machines/\(id).swiftvm",
            configuration: VMConfiguration(id: id, name: name, os: linux, cpuCount: 2, memorySize: 1 << 30, disks: []),
            state: .stopped, activity: nil, activityProgress: nil, snapshots: [], usage: nil,
            allocatedDiskSize: 0, diskGrowthNote: "", setupTitle: nil, setupActivity: nil, address: nil, sshCommand: nil,
            message: nil, lastError: nil, notice: nil, canSuspend: false, isRestartPending: false, hasDisplay: false,
            displaySize: nil, wantedDisplaySize: nil, hasStartingDisplaySize: false, startsAtDisplaySize: false,
            isDisplaySharp: false, offersGuestTools: false, isInstallingGuestTools: false, guestToolsActionTitle: "",
            guestToolsVersion: nil, isLocked: false, offersLock: false, hasAgentMountedSharedFolders: false,
            canShowGuestWindows: false, usbDevices: [], portForwardStatuses: [:]
        )
    }

    private func host(cpuCount: Int) -> HostSnapshot {
        let folder = URL(filePath: "/Machines")
        return HostSnapshot(
            settings: .init(downloadsDirectory: folder, deletesMachinesPermanently: false, prefersDXMT: false),
            machinesDirectory: folder, defaultMachinesDirectory: folder, templatesDirectory: folder,
            defaultTemplatesDirectory: folder, isTemplatesDirectoryMissing: false, defaultDownloadsDirectory: folder,
            isUsingDefaultDownloadsDirectory: true, isSSHIncludeInstalled: false, subnet: nil, hostAddress: nil,
            usb: .init(availability: .starting, failure: nil, devices: [], holders: [:], rules: [:]),
            qemu: .init(isAvailable: false, canAccelerateGraphics: false, canAccelerateWindowsGraphics: false, canUseD3DMetal: false),
            windowsGraphics: .init(d3dMetal: nil, d3dMetalVersion: nil, hasRosetta: false, directXBackend: nil),
            isBridgingEntitled: false, bridgedInterfaces: [], isNestedVirtualizationSupported: false, isLinuxRosettaInstalled: false,
            cpuCount: cpuCount, maximumGuestMemorySize: 1 << 30, maximumDiskGigabytes: 128, recommendations: [],
            generalError: nil, templateProblem: nil, unavailableMachines: [], templates: []
        )
    }

    @Test func replacementsKeepLibraryOrderAndRemovalsUseIDs() {
        let model = ClientModel()
        let first = machine("Web"), second = machine("Build"), third = machine("Test")
        let creation = CreationSnapshot(id: UUID(), name: third.name, os: linux, status: "Creating", fraction: 0, errorMessage: nil, machineID: nil)
        model.apply(.snapshot(.init(machines: [first, second], creations: [creation], host: host(cpuCount: 4))))
        #expect(model.machines == [first, second])
        #expect(model.creations == [creation])
        #expect(model.host?.cpuCount == 4)

        let renamed = machine("Server", id: first.id)
        let done = CreationSnapshot(id: creation.id, name: third.name, os: linux, status: "Done", fraction: 1, errorMessage: nil, machineID: third.id)
        model.apply(.machine(renamed))
        model.apply(.machine(third))
        model.apply(.creation(done))
        model.apply(.host(host(cpuCount: 8)))
        #expect(model.machines == [renamed, second, third])
        #expect(model.machine(id: first.id) == renamed)
        #expect(model.creations == [done])
        #expect(model.host?.cpuCount == 8)

        model.apply(.creationRemoved(creation.id))
        model.apply(.machineRemoved(second.id))
        #expect(model.creations.isEmpty)
        #expect(model.machine(id: second.id) == nil)
        #expect(model.machines == [renamed, third])
    }

    @Test func aFreshSnapshotReplacesMissedChangesAndResetsBackoff() {
        let model = ClientModel()
        let original = machine("Web")
        model.apply(.snapshot(.init(machines: [original], creations: [], host: host(cpuCount: 4))))
        let failure = ControlSocketError.connectionClosed
        let delays = (0..<7).map { _ in model.disconnected(failure) }
        #expect(delays == [1, 2, 4, 8, 16, 30, 30].map { Duration.seconds($0) })
        #expect(model.connectionError?.message == failure.localizedDescription)

        let added = machine("Build")
        model.apply(.snapshot(.init(machines: [added], creations: [], host: host(cpuCount: 8))))
        #expect(model.connectionError == nil)
        #expect(model.machines == [added])
        #expect(model.host?.cpuCount == 8)
        #expect(model.disconnected(failure) == .seconds(1))
    }
}
