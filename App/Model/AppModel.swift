import AgentControl
import AppKit
import Observation
import QEMUEngine
import SwiftVMProtocol
import VMControl
import VMCore
import VMDaemon

/// The app's windows and sessions, and the host they share.
@Observable
final class AppModel {
    static let shared = AppModel()

    let host: MachineHost

    /// Machines that are still being downloaded or prepared.
    var creations: [MachineCreation] = []
    /// Machines whose own window is open; their errors are shown there instead of in the menu bar panel.
    var openMachineWindows: Set<UUID> = []
    /// Machines in Seamless Mode, whose guest's windows are on the Mac one by one. The one used last is
    /// at the end.
    var seamlessMachineIDs: [UUID] = []
    @ObservationIgnored var seamlessSessions: [UUID: SeamlessSession] = [:]
    /// Machines whose guest is being asked to let the guest tools read its screen right now. The app
    /// uses the guest's mouse and keyboard for that, which two askers would do across each other.
    @ObservationIgnored var machinesBeingAllowed: Set<UUID> = []
    /// macOS machines whose first setup, from the SSH key to letting automation work the desktop, the
    /// app is still carrying out. `swiftvm wait` waits for it, so nothing else works the guest meanwhile.
    @ObservationIgnored var machinesBeingSetUp: Set<UUID> = []
    /// Why a new macOS machine's setup didn't let automation work its desktop, for `swiftvm wait` to say.
    @ObservationIgnored var automationSetupProblems: [UUID: String] = [:]
    /// What remembers each machine's desktop between one `swiftvm control` and the next.
    @ObservationIgnored var machineControllers: [UUID: (run: Int, controller: MachineController)] = [:]
    /// Whether the app's item is in the menu bar. It always is: with no window open the item is all there
    /// is of the app. macOS lets an item be dragged out of the menu bar all the same, so one that is
    /// taken out is put back.
    var isMenuBarItemInserted = true {
        didSet {
            guard !isMenuBarItemInserted else { return }
            Task { isMenuBarItemInserted = true }
        }
    }
    /// Whether the Templates window is open, or was just asked for. What goes wrong with saving a
    /// template is said there then, and otherwise wherever the machine's errors are.
    @ObservationIgnored var isShowingTemplates = false
    /// Opens the app's windows.
    @ObservationIgnored let windows = AppWindows()
    @ObservationIgnored private var controlServer: ControlServer?
    /// The last duplication that was started. Each waits for the one before it, so that two of them can't
    /// pick the same name or SSH alias for their copies.
    @ObservationIgnored var lastDuplication: Task<Void, Never>?
    /// The moves to another folder that are under way, by machine, for calling one off.
    @ObservationIgnored var moves: [UUID: Task<Void, any Error>] = [:]
    /// The disks that are being converted, by machine, for calling one off.
    @ObservationIgnored var conversions: [UUID: Task<Void, any Error>] = [:]
    /// The templates that are being saved, by the machine each is saved from, for calling one off.
    @ObservationIgnored var templateSaves: [UUID: Task<VMTemplate, any Error>] = [:]
    /// Set once the app has agreed to quit for the command-line tool, where there is nobody to ask what
    /// to do with machines. See ``quitUnattended()``.
    @ObservationIgnored private(set) var isQuittingUnattended = false
    @ObservationIgnored private var unattendedQuitTimer: Timer?
    /// Set once the user has said how to quit with machines running, and those are being suspended or
    /// shut down. See ``closeDown()``.
    @ObservationIgnored private(set) var isClosingDown = false

    private static let deletesMachinesPermanentlyKey = "deletesMachinesPermanently"

    /// Machines that are deleted are removed for good at once, rather than moved to the Trash. Their
    /// space is free then, which matters with many machines made by agents and scripts.
    var deletesMachinesPermanently = UserDefaults.standard.bool(forKey: AppModel.deletesMachinesPermanentlyKey) {
        didSet { UserDefaults.standard.set(deletesMachinesPermanently, forKey: Self.deletesMachinesPermanentlyKey) }
    }

    private init() {
        do {
            host = try MachineHost(qemuInstallation: QEMUInstallation.inApp())
        } catch {
            EntryPoint.cannotOpenLibrary(error)
        }
        host.onGuestWindowsChange = { [weak self] machine in self?.seamlessSessions[machine.id]?.scheduleUpdate() }
        host.creationNames = { [weak self] in self?.creations.map(\.name) ?? [] }
        startControlServer()
    }

    /// Lets the `swiftvm` command-line tool drive the app.
    private func startControlServer() {
        do {
            controlServer = try ControlServer(
                ownership: host.libraryOwnership,
                handler: { [weak self] request in
                    await self?.handle(request) ?? .failure("\(AppIdentity.current.name) is shutting down.")
                },
                streamHandler: { [weak self] request in
                    await self?.openStream(request) ?? (.failure("\(AppIdentity.current.name) is shutting down."), nil)
                }
            )
        } catch {
            // The app works without the command-line tool; don't interrupt launch for this.
            NSLog("SwiftVM: control socket unavailable: \(error.localizedDescription)")
        }
    }

    func stopControlServer() {
        controlServer?.invalidate()
        controlServer = nil
    }

    // MARK: Terminal

    func copySSHCommand(for machine: VirtualMachine) {
        guard let command = host.sshCommand(for: machine) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    /// Opens a terminal window connected to the guest.
    func openTerminal(for machine: VirtualMachine) {
        guard let command = host.sshCommand(for: machine) else { return }
        let alias = machine.configuration.ssh.alias
        if host.isSSHIncludeInstalled, let url = URL(string: "ssh://\(alias)") {
            // Goes to the user's default terminal app.
            NSWorkspace.shared.open(url)
            return
        }
        runInTerminal(["exec \(command)"], scriptName: "swiftvm-ssh-\(alias)")
    }

    /// The `swiftvm` tool that ships inside the app, if this build has one.
    var commandLineToolURL: URL? {
        let url = Bundle.main.bundleURL.appending(path: "Contents/Helpers/swiftvm")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Opens a terminal window on the guest's serial console, which works without a network and before
    /// the guest has finished starting.
    func openSerialConsole(for machine: VirtualMachine) {
        guard let tool = commandLineToolURL else { return }
        var lines: [String] = []
        // The tool has to look where this copy keeps its data. A copy that was told to keep it elsewhere
        // tells the tool as well; one that wasn't makes sure the shell's own settings don't either.
        if let home = ProcessInfo.processInfo.environment[ControlPaths.homeEnvironmentKey], !home.isEmpty {
            lines.append("export \(ControlPaths.homeEnvironmentKey)=\(MachineHost.shellQuoted(home))")
        } else {
            lines.append("unset \(ControlPaths.homeEnvironmentKey)")
        }
        lines.append("exec \(MachineHost.shellQuoted(tool.path)) console \(machine.id.uuidString)")
        runInTerminal(lines, scriptName: "swiftvm-console-\(machine.id.uuidString.prefix(8))")
    }

    /// Runs shell commands in a new window of the user's terminal app.
    private func runInTerminal(_ lines: [String], scriptName: String) {
        let script = FileManager.default.temporaryDirectory.appending(path: "\(scriptName).command")
        do {
            try (["#!/bin/zsh"] + lines).joined(separator: "\n").appending("\n").write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch {
            host.generalError = VMErrorInfo(title: "Couldn't open Terminal", message: error.localizedDescription)
        }
    }

    // MARK: Machines

    /// Asks the guest to shut down, or to restart once it has.
    ///
    /// A guest with the guest tools just does it. macOS without them answers with a dialog on its own
    /// screen, so the machine's window is brought up for someone to see it. Without an answer the machine
    /// simply stays running.
    ///
    /// - Parameter activatingApp: Also bring the app forward for that dialog, for a request that was
    ///   made by someone at this Mac rather than by the command-line tool.
    @discardableResult
    func shutDown(_ machine: VirtualMachine, thenRestart: Bool = false, activatingApp: Bool = false) async -> ShutdownRequest? {
        let request = thenRestart ? await machine.restart() : await machine.shutDown()
        if request == .powerButton, machine.configuration.asksBeforeShuttingDown {
            windows.showMachine(machine.id, activatingApp: activatingApp)
        }
        return request
    }

    /// The user has said how to quit with machines running. From here until the app is gone nothing
    /// starts and the command-line tool is turned down: a machine that came up now, or a snapshot that
    /// began, would be cut off by the quit.
    func closeDown() {
        isClosingDown = true
        host.library.allowsStarting = false
    }

    /// Shuts down the machines that are up because the app is about to quit, and returns when none is
    /// left running. Call ``closeDown()`` first.
    ///
    /// Running guests with the guest tools are asked through them and shut down properly; they get a
    /// moment for it, and so do guests that were already on their way down. Everything else is stopped
    /// outright: there is no telling how long another guest would take, or whether it would put up a
    /// question that nobody is going to answer.
    func shutDownForQuit(_ machines: [VirtualMachine], patience: Duration = .seconds(45)) async {
        for machine in machines where machine.state == .running && machine.agent.isConnected {
            await machine.shutDown()
        }
        // A macOS guest that was asked with the power button is waiting for an answer on its screen,
        // not shutting down. Its agent, had it one, would have been asked instead.
        func isOnItsWayDown(_ machine: VirtualMachine) -> Bool {
            machine.state == .stopping && (machine.agent.isConnected || !machine.configuration.asksBeforeShuttingDown)
        }
        let deadline = ContinuousClock.now + patience
        while machines.contains(where: isOnItsWayDown), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        for machine in machines where machine.state.isActive {
            await machine.forceStop()
        }
    }

    func delete(_ machine: VirtualMachine) {
        do {
            try remove(machine)
        } catch {
            host.generalError = VMErrorInfo(title: "Couldn't delete “\(machine.name)”", message: error.localizedDescription)
        }
    }

    /// Deletes each of `machines`. One that can't be deleted, as one that was started in the meantime,
    /// doesn't keep the others from it; what went wrong is said once for all of them.
    func delete(_ machines: [VirtualMachine]) {
        var problems: [String] = []
        for machine in machines {
            do {
                try remove(machine)
            } catch {
                problems.append("“\(machine.name)”: \(error.localizedDescription)")
            }
        }
        guard !problems.isEmpty else { return }
        host.generalError = VMErrorInfo(
            title: problems.count == 1 ? "Couldn't delete a virtual machine" : "Couldn't delete \(problems.count) virtual machines",
            message: problems.joined(separator: "\n")
        )
    }

    /// Takes the machine out of the library and its files to the Trash or away for good, as set in Settings.
    private func remove(_ machine: VirtualMachine) throws {
        let alias = machine.configuration.ssh.alias
        try host.library.remove(machine, movingToTrash: !deletesMachinesPermanently)
        if !alias.isEmpty {
            host.sshWriter.forgetHostKey(for: alias)
        }
    }

    func revealInFinder(_ machine: VirtualMachine) {
        NSWorkspace.shared.activateFileViewerSelecting([machine.bundle.url])
    }

    var activeMachines: [VirtualMachine] {
        host.library.machines.filter(\.state.isActive)
    }

    /// Whether a snapshot, a copy, a resize, a move or the saving of a template is under way on any
    /// machine.
    var isWorkingOnMachineFiles: Bool {
        host.library.machines.contains { $0.activity != nil }
    }

    /// The machines that are on their way to another disk, which unlike the rest of the work on a
    /// machine's files can take a long time.
    var machinesBeingMoved: [VirtualMachine] {
        host.library.machines.filter { moves[$0.id] != nil }
    }

    /// Returns once no machine's files are being worked on. That work is short, or was called off
    /// if it wasn't, as a move and a template that is being saved are, and stopping the app in the
    /// middle of it could leave a machine half saved.
    func waitForWorkOnMachineFiles() async {
        while isWorkingOnMachineFiles {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Creations that are still working (not failed and waiting to be dismissed).
    var creationsInProgress: [MachineCreation] {
        creations.filter { $0.errorMessage == nil }
    }

    // MARK: Quitting

    /// Quits for the command-line tool, a moment from now so that the tool gets its answer first. Call it
    /// only when no machine is running.
    ///
    /// From here on nothing starts, and further requests from the tool are turned down. That is what
    /// makes it safe to quit without the dialog that asks what to do with running machines: none can
    /// have come up between the check and the quit.
    func quitUnattended() {
        isQuittingUnattended = true
        host.library.allowsStarting = false
        unattendedQuitTimer = AppDelegate.terminate(after: 0.2)
    }

    /// Goes back to normal after a quit for the command-line tool was called off.
    func cancelUnattendedQuit() {
        isQuittingUnattended = false
        isClosingDown = false
        host.library.allowsStarting = true
        unattendedQuitTimer?.invalidate()
        unattendedQuitTimer = nil
    }
}
