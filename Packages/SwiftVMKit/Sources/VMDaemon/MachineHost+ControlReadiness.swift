import Foundation
import GuestChannel
import SwiftVMProtocol
import VMControl
import VMCore

extension MachineHost {
    /// How far a machine is from being ready for `exec`, `cp` and `control`.
    private enum Readiness {
        case ready
        /// Still on its way, busy with what is said.
        case waiting(String)
        /// It won't get there by itself, for the reason that is said.
        case failed(String)
    }

    /// Waits until a machine that is up, or coming up, is ready to be worked by scripts and agents: its
    /// guest tools answer, the setup it was created with has come to its end, restarts included, and a
    /// desktop it logs in to by itself is logged in, so that `swiftvm control` knows what is on it. Returns what is in
    /// the way if it doesn't get there in time.
    func waitUntilReady(_ machine: VirtualMachine, timeout: Duration) async -> String? {
        let deadline = ContinuousClock.now + timeout
        var hasDesktop: Bool?
        while true {
            // A machine that is down isn't on its way to anything. One that restarts at the end of its
            // setup is down for a moment, on its way back up.
            let isUp = machine.state.isActive && machine.state != .stopping && machine.state != .suspending
            guard isUp || machine.isRestartPending else { return "“\(machine.name)” isn't running." }
            switch await readiness(of: machine, hasDesktop: &hasDesktop) {
            case .ready:
                return nil
            case .failed(let reason):
                return reason
            case .waiting(let what):
                guard ContinuousClock.now < deadline else {
                    let alias = machine.configuration.ssh.alias.isEmpty ? machine.id.uuidString : machine.configuration.ssh.alias
                    return "“\(machine.name)” isn't ready yet: \(what). `swiftvm wait \(alias)` waits on."
                }
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// Says `yes` in a macOS or Linux guest whose desktop logs in to an account by itself when the
    /// system starts: macOS's automatic login, or that of GDM, SDDM or LightDM, the login screens of
    /// SwiftVM's desktops.
    private static let logsInByItself = """
        if [ "$(uname -s)" = Darwin ]; then
            defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser > /dev/null 2>&1 && echo yes || echo no
        elif [ -e /etc/systemd/system/display-manager.service ] && {
            grep -qsi '^ *AutomaticLoginEnable *= *true' /etc/gdm3/custom.conf /etc/gdm/custom.conf ||
            grep -rqs '^ *User *= *[^ ]' /etc/sddm.conf /etc/sddm.conf.d ||
            grep -rqs '^ *autologin-user *= *[^ ]' /etc/lightdm; }; then
            echo yes
        else
            echo no
        fi
        """

    private func readiness(of machine: VirtualMachine, hasDesktop: inout Bool?) async -> Readiness {
        let isWindowsBeingInstalled = machine.configuration.os.family == .windows && machine.configuration.installation.attachesSeedImage
        guard machine.state == .running, machine.agent.isConnected else {
            if isWindowsBeingInstalled { return .waiting("Windows is being installed") }
            if machinesBeingSetUp.contains(machine.id) { return .waiting("macOS is setting up its account") }
            return .waiting("its guest tools haven't answered. If they aren't installed, `swiftvm install-tools` installs them")
        }
        if let setup = machine.agent.setup {
            let step = setup.step.map { ": \($0)" } ?? ""
            switch setup.state {
            case .pending, .running:
                return .waiting("\(setup.title)\(step)")
            case .failed:
                let what = setup.name ?? "The setup script"
                let place = setup.step.map { ", at “\($0)”" } ?? ""
                guard machine.configuration.os.family == .linux else {
                    return .failed("\(what) couldn't be set up in “\(machine.name)”\(place).")
                }
                let alias = machine.configuration.ssh.alias.isEmpty ? machine.id.uuidString : machine.configuration.ssh.alias
                return .failed("\(what) couldn't be set up in “\(machine.name)”\(place). What it printed is in \(GuestIntegration.setupLogPath) in the guest. To run it again: swiftvm exec \(alias) --root -- systemctl start swiftvm-setup")
            case .finished:
                break
            }
        }
        // Windows starts once more at the end of its setup, which the app finishes as it stops.
        if isWindowsBeingInstalled { return .waiting("Windows is finishing its setup, and restarts") }
        // A new macOS machine is ready once the app has finished setting it up: until then it may still
        // be clicking through the guest's System Settings and typing the password there.
        if machinesBeingSetUp.contains(machine.id) {
            return .waiting("the guest tools are being installed and allowed to read the desktop")
        }
        // Said once: whoever waits next has been told, or has seen to it.
        if let problem = automationSetupProblems.removeValue(forKey: machine.id) {
            return .failed("“\(machine.name)” is running, but its setup didn't let the guest tools read its desktop: \(problem)")
        }
        // A locked guest tells nothing of its desktop: it is as ready as it gets.
        guard machine.configuration.automation.isAllowed, !machine.agent.isLocked, machine.agent.offers(GuestFeature.accessibility),
              machine.agent.offers(GuestFeature.exec)
        else { return .ready }
        // A desktop is waited for only where it logs in by itself, as SwiftVM sets them up: one that
        // waits for someone at its login screen would be waited for in vain.
        if hasDesktop == nil {
            switch machine.configuration.os.family {
            case .windows:
                // Windows Setup is told to log in by itself, for good.
                hasDesktop = true
            case .macOS, .linux:
                let probe = GuestJob.exec(.init(arguments: ["/bin/sh", "-c", Self.logsInByItself], user: "root"))
                guard let said = try? await machine.collect(probe, patience: 10) else {
                    return .waiting("its guest tools are starting")
                }
                hasDesktop = String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "yes"
            }
        }
        guard hasDesktop == true else { return .ready }
        do {
            let said = try await machine.collect(.tree(.init(depth: 1)), patience: 20)
            // A session that has only just begun lists nothing yet, and doesn't take much.
            let tree = try? JSONSerialization.jsonObject(with: said) as? [String: Any]
            guard (tree?["applications"] as? [Any])?.isEmpty == false else { return .waiting("its desktop is still starting") }
            return .ready
        } catch GuestJobError.refused(let reason) where !reason.contains("logged in") {
            // There is a desktop, whose parts can't be told: macOS not letting them be read, a locked
            // Windows, missing packages. `control` works from the pixels, and says why.
            return .ready
        } catch {
            return .waiting("its desktop isn't logged in yet")
        }
    }

    /// Waits until `creation` has put its machine in the library. Returns why not, if it doesn't.
    func waitForCreation(_ creation: MachineCreation, timeout: Duration) async -> String? {
        let deadline = ContinuousClock.now + timeout
        while creations.contains(where: { $0.id == creation.id }) {
            if let message = creation.errorMessage {
                return "“\(creation.name)” couldn't be created: \(message)"
            }
            guard ContinuousClock.now < deadline else {
                let progress = creation.fraction.map { " (\(Int(($0 * 100).rounded()))%)" } ?? ""
                return "“\(creation.name)” isn't ready yet: it is still being created, \(creation.status)\(progress). `swiftvm wait \(shellWord(creation.name))` waits on."
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return nil
    }

    func waitForState(of machine: VirtualMachine, timeout: Duration, where condition: (VMState) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition(machine.state) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return true
    }
}
