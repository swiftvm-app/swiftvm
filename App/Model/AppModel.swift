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
    static let shared: AppModel = {
        do {
            let host = try MachineHost(
                qemuInstallation: QEMUInstallation.inApp(),
                guestAgentProgram: Bundle.main.bundleURL.appending(path: "Contents/Helpers/swiftvm-agent")
            )
            return AppModel(host: host)
        } catch {
            EntryPoint.cannotOpenLibrary(error)
        }
    }()

    let host: MachineHost

    /// Machines whose own window is open; their errors are shown there instead of in the menu bar panel.
    var openMachineWindows: Set<UUID> = []
    /// Machines in Seamless Mode, whose guest's windows are on the Mac one by one. The one used last is
    /// at the end.
    var seamlessMachineIDs: [UUID] = []
    @ObservationIgnored var seamlessSessions: [UUID: SeamlessSession] = [:]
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

    init(host: MachineHost) {
        self.host = host
        host.onGuestWindowsChange = { [weak self] machine in self?.seamlessSessions[machine.id]?.scheduleUpdate() }
        host.showMachine = { [windows] machine, activatingApp in windows.showMachine(machine.id, activatingApp: activatingApp) }
        host.isShowingModal = { NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil } }
        host.onQuitUnattended = { AppDelegate.quitUnattended() }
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

    func revealInFinder(_ machine: VirtualMachine) {
        NSWorkspace.shared.activateFileViewerSelecting([machine.bundle.url])
    }
}
