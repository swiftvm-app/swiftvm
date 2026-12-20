import Foundation
import GuestChannel
import SwiftVMProtocol
import VMCore
import VMNetworking

extension MachineHost {
    public func snapshot(of machine: VirtualMachine) -> MachineSnapshot {
        var statuses: [String: MachineSnapshot.PortForwardStatus] = [:]
        for interface in machine.configuration.networkInterfaces {
            for forward in interface.portForwards {
                statuses[forward.id.uuidString] = switch portForwarder.statuses[forward.id] {
                case .starting: .starting
                case .listening: .listening
                case .failed(let reason): .failed(reason)
                case nil: nil
                }
            }
        }
        return MachineSnapshot(
            id: machine.id, bundlePath: machine.bundle.url.path, configuration: machine.configuration.forClient,
            state: machine.state, activity: machine.activity, activityProgress: machine.activityProgress,
            snapshots: machine.snapshots.map { snapshot in
                var copy = snapshot
                copy.configuration = snapshot.configuration.forClient
                return copy
            },
            usage: machine.usage, allocatedDiskSize: machine.allocatedDiskSize,
            diskGrowthNote: GuestIntegration.diskGrowthNote(for: machine.configuration),
            setupTitle: machine.setupTitle, setupActivity: machine.setupActivity,
            address: address(for: machine), sshCommand: sshCommand(for: machine),
            message: machine.message, lastError: machine.lastError, notice: machine.notice,
            canSuspend: machine.canSuspend, isRestartPending: machine.isRestartPending,
            shutdownConfirmation: machine.shutdownConfirmation,
            hasDisplay: machine.hasDisplay, displaySize: machine.displaySize, wantedDisplaySize: machine.wantedDisplaySize,
            hasStartingDisplaySize: machine.hasStartingDisplaySize, startsAtDisplaySize: machine.startsAtDisplaySize,
            isDisplaySharp: machine.isDisplaySharp,
            offersGuestTools: offersGuestTools(for: machine), isInstallingGuestTools: isInstallingGuestTools(on: machine),
            guestToolsProgress: guestToolsInstallation.progress[machine.id],
            guestToolsActionTitle: guestToolsActionTitle(for: machine), guestToolsVersion: machine.agent.version,
            fileTransfer: machine.fileTransfer,
            isLocked: machine.agent.isLocked, offersLock: machine.agent.offers(GuestFeature.lock),
            hasAgentMountedSharedFolders: machine.hasAgentMountedSharedFolders, canShowGuestWindows: machine.canShowGuestWindows,
            usbDevices: machine.usbDevices, portForwardStatuses: statuses
        )
    }
}

extension VMConfiguration {
    /// Only the host needs the private key's location, including in saved snapshots and templates.
    var forClient: VMConfiguration {
        var copy = self
        copy.ssh.identityFile = nil
        return copy
    }
}
