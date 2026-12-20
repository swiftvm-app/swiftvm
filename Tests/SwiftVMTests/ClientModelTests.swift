import Foundation
import SwiftVMProtocol
import Testing
@testable import SwiftVM

func machineSnapshot(
    _ name: String, id: UUID = UUID(), os: GuestOS = GuestOS(family: .linux, productName: "Ubuntu 26.04 LTS"),
    state: VMState = .stopped, activity: VMActivity? = nil, error: VMErrorInfo? = nil, notice: VMErrorInfo? = nil,
    shutdownConfirmation: ShutdownConfirmation? = nil,
    guestToolsProgress: GuestToolsProgress? = nil, fileTransfer: FileTransferProgress? = nil
) -> MachineSnapshot {
    MachineSnapshot(
        id: id, bundlePath: "/Machines/\(id).swiftvm",
        configuration: VMConfiguration(id: id, name: name, os: os, cpuCount: 2, memorySize: 4 << 30, disks: []),
        state: state, activity: activity, activityProgress: nil, snapshots: [], usage: nil,
        allocatedDiskSize: 0, diskGrowthNote: "", setupTitle: nil, setupActivity: nil, address: nil, sshCommand: nil,
        message: error ?? notice, lastError: error, notice: notice, canSuspend: false, isRestartPending: false,
        shutdownConfirmation: shutdownConfirmation, hasDisplay: false,
        displaySize: nil, wantedDisplaySize: nil, hasStartingDisplaySize: false, startsAtDisplaySize: false,
        isDisplaySharp: false, offersGuestTools: false, isInstallingGuestTools: guestToolsProgress != nil,
        guestToolsProgress: guestToolsProgress, guestToolsActionTitle: "",
        guestToolsVersion: nil, fileTransfer: fileTransfer, isLocked: false, offersLock: false,
        hasAgentMountedSharedFolders: false, canShowGuestWindows: false, usbDevices: [], portForwardStatuses: [:]
    )
}

@MainActor
@Suite struct ClientModelTests {
    private let linux = GuestOS(family: .linux)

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
        let first = machineSnapshot("Web"), second = machineSnapshot("Build"), third = machineSnapshot("Test")
        let creation = CreationSnapshot(id: UUID(), name: third.name, os: linux, status: "Creating", fraction: 0, errorMessage: nil, machineID: nil)
        model.apply(.snapshot(.init(machines: [first, second], creations: [creation], host: host(cpuCount: 4))))
        #expect(model.machines == [first, second])
        #expect(model.creations == [creation])
        #expect(model.host?.cpuCount == 4)

        let renamed = machineSnapshot("Server", id: first.id)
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

    @Test func eachShutdownConfirmationIsShownOnceAcrossUpdatesAndReconnects() {
        let model = ClientModel()
        let id = UUID()
        let first = ShutdownConfirmation(interactive: false)
        let second = ShutdownConfirmation(interactive: true)
        var shown: [ShutdownConfirmation] = []
        model.onShutdownConfirmation = { machineID, confirmation in
            #expect(machineID == id)
            shown.append(confirmation)
        }
        let mac = GuestOS(family: .macOS)
        let waiting = machineSnapshot("Mac", id: id, os: mac, state: .stopping, shutdownConfirmation: first)
        let snapshot = StateEvent.snapshot(.init(machines: [waiting], creations: [], host: host(cpuCount: 4)))
        model.apply(snapshot)
        model.apply(.machine(waiting))
        model.apply(snapshot)
        #expect(shown == [first])

        model.apply(.machine(machineSnapshot("Mac", id: id, os: mac, state: .stopping, shutdownConfirmation: second)))
        #expect(shown == [first, second])
    }

    @Test func ignoresQuitAfterTheDaemonHasTimedOut() {
        let model = ClientModel()
        var quitting = false
        model.onAppQuit = { quitting = true }
        model.apply(.appQuit(deadline: 0))
        #expect(!quitting)
        model.apply(.appQuit(deadline: UInt64.max))
        #expect(quitting)
    }

    @Test func aFreshSnapshotReplacesMissedChangesAndResetsBackoff() throws {
        let model = ClientModel()
        let original = machineSnapshot("Web")
        model.apply(.snapshot(.init(machines: [original], creations: [], host: host(cpuCount: 4))))
        let failure = ControlSocketError.connectionClosed
        let delays = (0..<7).map { _ in model.disconnected(failure) }
        #expect(delays == [1, 2, 4, 8, 16, 30, 30].map { Duration.seconds($0) })
        #expect(model.connectionError?.message == failure.localizedDescription)
        model.dismiss(try #require(model.connectionError))
        #expect(model.connectionError == nil)
        #expect(model.connectionStatus != nil)
        #expect(model.disconnected(failure) == .seconds(30))
        #expect(model.connectionError == nil)

        let added = machineSnapshot("Build")
        model.apply(.snapshot(.init(machines: [added], creations: [], host: host(cpuCount: 8))))
        #expect(model.connectionError == nil)
        #expect(model.connectionStatus == nil)
        #expect(model.machines == [added])
        #expect(model.host?.cpuCount == 8)
        #expect(model.disconnected(failure) == .seconds(1))
        #expect(model.connectionError != nil)
    }
}
