import Foundation
import SSHIntegration
import SwiftVMProtocol
import VMCore

extension MachineHost {
    /// Rewrites the generated SSH configuration from the current library.
    func syncSSHConfiguration() {
        let entries = library.machines.compactMap { machine -> SSHHostEntry? in
            let configuration = machine.configuration
            guard !configuration.ssh.alias.isEmpty, let address = address(for: machine) else { return nil }
            return SSHHostEntry(
                alias: configuration.ssh.alias,
                hostName: address,
                user: configuration.ssh.user.isEmpty ? nil : configuration.ssh.user,
                port: configuration.ssh.port,
                identityFile: configuration.ssh.identityFile
            )
        }
        do {
            try sshWriter.write(entries)
        } catch {
            generalError = VMErrorInfo(title: "Couldn't update the SSH configuration", message: error.localizedDescription)
        }
    }

    /// Adds or removes the `Include` line in `~/.ssh/config`.
    public func setSSHIncludeInstalled(_ installed: Bool) {
        do {
            if installed {
                syncSSHConfiguration()
                try sshWriter.installInclude()
            } else {
                try sshWriter.removeInclude()
            }
        } catch {
            generalError = VMErrorInfo(title: "Couldn't change ~/.ssh/config", message: error.localizedDescription)
        }
        isSSHIncludeInstalled = sshWriter.isIncludeInstalled
    }

    /// Only offer a command for a reachable alias that SSH will read as a host.
    public func sshCommand(for machine: VirtualMachine) -> String? {
        let alias = machine.configuration.ssh.alias
        guard SSHConfigWriter.isValidAlias(alias), !alias.hasPrefix("-"), address(for: machine) != nil else { return nil }
        if isSSHIncludeInstalled {
            return "ssh \(alias)"
        }
        // Without the Include line, point ssh at the generated file explicitly.
        return "ssh -F \(Self.shellQuoted(sshWriter.generatedConfigURL.path)) \(alias)"
    }

    public static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Sets the clock of a guest that has just been resumed and thinks it is still the moment it was
    /// suspended. A guest with the agent has it set through the agent, by the machine itself. Without
    /// one, this works for Linux guests that let the host sign in and use `sudo`; others are left to
    /// their own time service.
    func correctClock(of machine: VirtualMachine) {
        let configuration = machine.configuration
        guard configuration.os.family == .linux else { return }
        let alias = configuration.ssh.alias
        let configURL = sshWriter.generatedConfigURL
        Task {
            // An agent that is there answers at once, and it is known at once when there is none.
            guard await !machine.agent.waitUntilConnected(timeout: .seconds(2)), !alias.isEmpty else { return }
            await Task.detached(priority: .utility) {
                // The guest's network needs a moment to notice it is back.
                for _ in 0..<5 {
                    if (try? GuestClock.setFromHardwareClock(on: alias, configURL: configURL)) != nil { return }
                    try? await Task.sleep(for: .seconds(2))
                }
            }.value
        }
    }
}
