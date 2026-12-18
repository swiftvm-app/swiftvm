import AppKit
import SwiftVMProtocol
import VMControl
import VMCore

/// Putting the `swiftvm` tool on the `PATH`, for the button in Settings.
nonisolated struct CommandLineTool {
    private let link: CommandLineToolLink
    private let status: CommandLineToolLink.Status

    var url: URL { link.toolURL }
    var folder: String { link.linkURL.deletingLastPathComponent().path }
    var isInstalled: Bool { status == .installed }

    @concurrent static func read(at url: URL) async -> Self {
        let link = CommandLineToolLink(toolURL: url)
        return Self(link: link, status: link.status)
    }

    var statusText: String {
        switch status {
        case .installed:
            "Installed at \(link.linkURL.path)"
        case .notInstalled:
            "Not installed"
        case .occupied(let target?):
            // Another copy of the app, or one that has been moved or deleted since.
            "\(link.linkURL.path) leads to \((target as NSString).abbreviatingWithTildeInPath). Installing points it at this copy of SwiftVM."
        case .occupied(nil):
            "Something else is at \(link.linkURL.path). Installing replaces it, unless it is a folder."
        }
    }

    /// Installs or removes the link. `/usr/local/bin` usually belongs to the system; then macOS asks for
    /// an administrator's password first.
    ///
    /// - Returns: What went wrong, or `nil` if nothing did. Cancelling the password dialog isn't a problem.
    @concurrent func setInstalled(_ installed: Bool) async -> String? {
        do {
            try installed ? link.install() : link.remove()
            return nil
        } catch where !CommandLineToolLink.isLackOfRights(error) {
            // A folder in the way, a volume that can't be written to: no password would help.
            return error.localizedDescription
        } catch {
            // Not allowed to. The same again, as an administrator.
        }
        let script = CommandLineToolLink.administratorScript(
            running: installed ? link.installCommand : link.removeCommand,
            prompt: installed
                ? "\(AppIdentity.current.name) wants to add the swiftvm command to \(folder)."
                : "\(AppIdentity.current.name) wants to remove the swiftvm command from \(folder)."
        )
        do {
            // The dialog stays up for as long as the user takes; keep the app responsive meanwhile.
            _ = try await Task.detached { try ProcessRunner.run("/usr/bin/osascript", ["-e", script]) }.value
            return nil
        } catch let failure as ProcessRunner.Failure where CommandLineToolLink.isCancellation(failure.output.standardError) {
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// Terminal windows use the tool and the SSH configuration belonging to this copy of the app.
extension AppModel {
    func copySSHCommand(for machine: MachineSnapshot) {
        guard let command = machine.sshCommand else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    /// Opens a terminal window connected to the guest.
    func openTerminal(for machine: MachineSnapshot) {
        guard machine.sshCommand != nil else { return }
        let alias = machine.configuration.ssh.alias
        if client.host?.isSSHIncludeInstalled == true, let url = URL(string: "ssh://\(alias)"), url.host == alias {
            // Goes to the user's default terminal app.
            NSWorkspace.shared.open(url)
            return
        }
        // The command on the stream is for display. Pass the selected host as one argument to ssh.
        let config = CommandLineToolLink.shellQuoted(ControlPaths.sshConfig.path)
        runInTerminal(["exec ssh -F \(config) -- \(CommandLineToolLink.shellQuoted(alias))"], scriptName: "swiftvm-ssh-\(machine.id.uuidString.prefix(8))")
    }

    /// The `swiftvm` tool that ships inside the app, if this build has one.
    var commandLineToolURL: URL? {
        let url = Bundle.main.bundleURL.appending(path: "Contents/Helpers/swiftvm")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Opens a terminal window on the guest's serial console, which works without a network and before
    /// the guest has finished starting.
    func openSerialConsole(for machine: MachineSnapshot) {
        guard let tool = commandLineToolURL else { return }
        var lines: [String] = []
        // The tool has to look where this copy keeps its data. A copy that was told to keep it elsewhere
        // tells the tool as well; one that wasn't makes sure the shell's own settings don't either.
        if let home = ProcessInfo.processInfo.environment[ControlPaths.homeEnvironmentKey], !home.isEmpty {
            lines.append("export \(ControlPaths.homeEnvironmentKey)=\(CommandLineToolLink.shellQuoted(home))")
        } else {
            lines.append("unset \(ControlPaths.homeEnvironmentKey)")
        }
        lines.append("exec \(CommandLineToolLink.shellQuoted(tool.path)) console \(machine.id.uuidString)")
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
            client.generalError = VMErrorInfo(title: "Couldn't open Terminal", message: error.localizedDescription)
        }
    }
}
