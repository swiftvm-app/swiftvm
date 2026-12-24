import AppKit
import Observation
import VMControl
import VMCore

@MainActor
public enum MachineDaemon {
    public static func run() throws {
        // The hidden display views and workspace notifications need AppKit's main run loop.
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        let host = try MachineHost.forDaemon()
        let idle = DaemonIdleMonitor(host: host)
        let signals = [SIGTERM, SIGINT].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                Task { await host.stopForSignal() }
            }
            source.resume()
            return source
        }
        try host.startControlServer(connectionChanged: idle.connectionChanged)
        let displays = try DisplayListener(service: DaemonAgent.current.displayService, host: host)
        host.runners.onAddedChange = { try DaemonAgent.current.install() }
        host.runners.resume()
        idle.observeHost()
        withExtendedLifetime((signals, displays)) { application.run() }
    }
}

extension MachineHost {
    /// A signal can't be refused. Close the start gate and take the socket away before waiting
    /// for machines, so no new work can begin while they save their state.
    func beginSignalShutdown(forceAt: DispatchTime) -> Bool {
        guard !isStoppingForSignal, !isQuittingUnattended else { return false }
        isStoppingForSignal = true
        closeDown()
        stopControlServer()
        DispatchQueue.main.asyncAfter(deadline: forceAt) {
            for machine in self.activeMachines {
                Task { await self.stopAfterTimeout(machine) }
            }
        }
        return true
    }

    func stopForSignal() async {
        // Leave the last 12 seconds for a forced stop. QEMU can take ten seconds to exit.
        let forceAt = DispatchTime.now() + 43
        let quitInProgress = isClosingDown
        guard beginSignalShutdown(forceAt: forceAt) else { return }
        // A backend may never return from saving or stopping. Leave five seconds before launchd's limit.
        DispatchQueue.global().asyncAfter(deadline: forceAt + 12) {
            FileHandle.standardError.write(Data("swiftvm: Timed out stopping the virtual machines.\n".utf8))
            exit(EXIT_FAILURE)
        }
        await stopMachinesForSignal(forceAt: forceAt, quitInProgress: quitInProgress)
        exitAfterDownloads()
    }

    /// - Parameter quitInProgress: The user has just said how to quit, and that is being carried out.
    func stopMachinesForSignal(forceAt: DispatchTime, quitInProgress: Bool) async {
        cancelCreations()
        cancelMoves()
        cancelConversions()
        cancelTemplateSaves()
        let copies = Task { await runners.shutDown() }
        if quitInProgress {
            // Let the user's decision finish under the same deadlines. Starting a second
            // round of suspends could race the first one or override a shutdown request.
            let stopped = Observations { self.activeMachines.isEmpty }
            for await done in stopped where done { break }
        }
        // A copy that was made for a GitHub job is deleted, and never saved.
        let stops = activeMachines.filter { !$0.configuration.isRunnerCopy }.map { machine in
            Task {
                // A long copy on another disk mustn't keep this guest from suspending.
                let ready = Observations {
                    machine.activity == nil && (!machine.state.isTransitioning || machine.state == .stopping)
                }
                for await canStop in ready where canStop { break }
                guard DispatchTime.now() < forceAt else {
                    await machine.forceStop()
                    return
                }
                if machine.canSuspend { await machine.suspend() }
                if machine.state.isActive { await shutDownForQuit([machine]) }
            }
        }
        for stop in stops { await stop.value }
        await copies.value
        await waitForWorkOnMachineFiles()
    }

    private func stopAfterTimeout(_ machine: VirtualMachine) async {
        // A partial save would be mistaken for resumable memory on the next launch. A restore,
        // on the other hand, is reading a complete save that still belongs to the machine.
        if machine.state == .suspending {
            do {
                try machine.withPackageOwnership {
                    if unlink(machine.bundle.savedStateURL.path) != 0, errno != ENOENT {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
            } catch {
                FileHandle.standardError.write(Data("swiftvm: Couldn't remove unfinished saved state: \(error.localizedDescription)\n".utf8))
            }
        }
        await machine.forceStop()
    }
}
