import SwiftUI
import SwiftVMProtocol

/// The app's menus, which are in the menu bar while one of its windows is open: commands for the machine
/// in the focused window, and the ways to a new machine and to the app's settings.
struct MachineCommands: Commands {
    @FocusedValue(\.machineID) private var machineID
    @FocusedValue(\.machineActions) private var actions

    private var machine: MachineSnapshot? { machineID.flatMap { AppModel.shared.client.machine(id: $0) } }

    /// Nothing can be asked of a machine while its files are being worked on.
    private var state: VMState? {
        machine?.activity == nil ? machine?.state : nil
    }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if UpdateService.shared.isAvailable {
                Button("Check for Updates…") { UpdateService.shared.checkForUpdates() }
                    .disabled(!UpdateService.shared.canCheckForUpdates)
            }
        }

        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { AppModel.shared.windows.showAppSettings() }
                .keyboardShortcut(",")
        }

        CommandGroup(replacing: .newItem) {
            Button("New Virtual Machine…") { AppModel.shared.windows.showNewMachine() }
                .keyboardShortcut("n")
            Button("Templates…") { AppModel.shared.windows.showTemplates() }
        }

        CommandMenu("Virtual Machine") {
            Button(state == .suspended || state == .paused ? "Resume" : "Start") {
                guard let machine else { return }
                AppModel.shared.client.perform(machine.state == .paused ? .resume : .start, on: machine)
            }
            .keyboardShortcut("r")
            .disabled(!(state == .stopped || state == .suspended || state == .paused))

            Button("Suspend") {
                guard let machine else { return }
                AppModel.shared.client.perform(.suspend, on: machine)
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(machine?.canSuspend != true)

            Button("Pause") {
                guard let machine else { return }
                AppModel.shared.client.perform(.pause, on: machine)
            }
            .disabled(state != .running)

            Divider()

            Button("Restart") {
                guard let machine else { return }
                AppModel.shared.client.perform(.restart, on: machine)
            }
            .disabled(state != .running)

            Button("Shut Down") {
                guard let machine else { return }
                AppModel.shared.client.perform(.stop, on: machine)
            }
            .disabled(state != .running)

            Button("Force Stop") {
                guard let machine else { return }
                AppModel.shared.client.perform(.forceStop, on: machine)
            }
            .disabled(state?.isActive != true)

            Divider()

            Button("Take Snapshot") {
                guard let machine else { return }
                AppModel.shared.client.perform(.snapshot, on: machine)
                // Taking one is over in a moment; the list is where it shows up and can be given a name.
                actions?.showSnapshots()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(state == nil || state?.isTransitioning == true)

            Button("Snapshots…") { actions?.showSnapshots() }
                .disabled(machine == nil || actions == nil)

            Button("Duplicate") {
                guard let machine else { return }
                AppModel.shared.client.perform(.clone, on: machine)
            }
            .keyboardShortcut("d")
            .disabled(state != .stopped)

            Button("Save as Template") {
                guard let machine else { return }
                AppModel.shared.saveTemplateReportingErrors(of: machine)
            }
            .disabled(state != .stopped)

            Button("Settings…") { actions?.showSettings() }
                .disabled(machine == nil || actions == nil)

            Button("Enter Seamless Mode") {
                guard let machine else { return }
                AppModel.shared.enterSeamlessMode(machine)
            }
            .disabled(machine?.canShowGuestWindows != true || state != .running || machine.map(AppModel.shared.isSeamless) == true)

            Divider()

            Button("Copy SSH Command") {
                guard let machine else { return }
                AppModel.shared.copySSHCommand(for: machine)
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(machine?.sshCommand == nil)

            Button("Open in Terminal") {
                guard let machine else { return }
                AppModel.shared.openTerminal(for: machine)
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(machine?.state != .running)

            Button("Open Serial Console") {
                guard let machine else { return }
                AppModel.shared.openSerialConsole(for: machine)
            }
            .disabled(machine?.configuration.hasSerialConsole != true || AppModel.shared.commandLineToolURL == nil)

            Button(machine?.guestToolsActionTitle ?? "Install Guest Tools…") {
                guard let machine else { return }
                AppModel.shared.client.perform(.installToolsAutomatically, on: machine)
            }
            .disabled(machine.map { $0.offersGuestTools && !$0.isInstallingGuestTools } != true)
        }
    }
}
