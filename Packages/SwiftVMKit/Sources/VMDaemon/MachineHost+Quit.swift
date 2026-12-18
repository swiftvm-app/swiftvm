import Foundation
import SwiftVMProtocol
import VMCore

extension MachineHost {
    public enum QuitWork {
        case moves([VirtualMachine])
        case conversions([VirtualMachine])
        case templateSaves([VirtualMachine])
        case creations([MachineCreation])
    }

    public enum QuitAction {
        case suspend, shutDown
    }

    public enum QuitPlan {
        case cancel, retryWhenIdle, now
        case afterStopping(Task<Void, Never>)
    }

    /// Ask about each long operation before cancelling it. A machine stays where it was until a
    /// move, a disk conversion or a template save is complete.
    public func prepareToQuit(
        confirmCancellation: (QuitWork) -> Bool, chooseAction: ([VirtualMachine]) -> QuitAction?
    ) -> QuitPlan {
        let moving = machinesBeingMoved
        if !moving.isEmpty, !isQuittingUnattended {
            guard confirmCancellation(.moves(moving)) else { return .cancel }
            cancelMoves()
        }
        let converting = machinesBeingConverted
        if !converting.isEmpty, !isQuittingUnattended {
            guard confirmCancellation(.conversions(converting)) else { return .cancel }
            cancelConversions()
        }
        let saving = machinesBeingSavedAsTemplates
        if !saving.isEmpty, !isQuittingUnattended {
            guard confirmCancellation(.templateSaves(saving)) else { return .cancel }
            cancelTemplateSaves()
        }
        // A snapshot, a copy or a resize is over in a moment, and so is work that was called off.
        if isWorkingOnMachineFiles { return .retryWhenIdle }
        if isQuittingUnattended {
            // Nothing can start once a quit is agreed to. If a machine did, leave it running.
            guard activeMachines.isEmpty else { return .cancel }
            cancelCreations()
            return .now
        }
        let creating = creationsInProgress
        guard creating.isEmpty || confirmCancellation(.creations(creating)) else { return .cancel }
        cancelCreations()
        let active = activeMachines
        guard !active.isEmpty else { return .now }
        guard let action = chooseAction(active) else { return .cancel }

        closeDown()
        return .afterStopping(Task {
            // Something may have begun while the question was on the screen.
            await waitForWorkOnMachineFiles()
            switch action {
            case .suspend:
                for machine in active {
                    await machine.suspend()
                    // A machine that can't save its state is stopped instead, so quitting always completes.
                    if machine.state.isActive {
                        await machine.forceStop()
                    }
                }
            case .shutDown:
                await shutDownForQuit(active)
            }
        })
    }

    /// The client confirms cancellation of outstanding work before sending a stop decision.
    /// Leaving the guests running just detaches that client. Neither choice quits the daemon.
    func applyQuitDecision(_ decision: ControlRequest.QuitDecision) async throws {
        guard decision != .leaveRunning else { return }
        // A backend being constructed can't be stopped yet. A machine waiting for its old
        // backend to release its files can look stopped while it still has a restart pending.
        if let busy = library.machines.first(where: {
            $0.isRestartPending || ($0.state.isTransitioning && $0.state != .stopping)
        }) {
            throw VMError.invalidConfiguration("“\(busy.name)” is changing state. Try again in a moment.")
        }
        closeDown()
        defer { cancelUnattendedQuit() }
        while true {
            switch prepareToQuit(confirmCancellation: { _ in true }, chooseAction: { _ in
                decision == .suspend ? .suspend : .shutDown
            }) {
            case .retryWhenIdle:
                await waitForWorkOnMachineFiles()
                continue
            case .afterStopping(let task):
                await task.value
            case .now, .cancel:
                break
            }
            guard !library.machines.contains(where: { $0.state.isActive || $0.isRestartPending }) else {
                throw VMError.invalidConfiguration("A virtual machine is still active. Try again in a moment.")
            }
            return
        }
    }

    func cancelCreations() {
        for creation in creations {
            creation.task?.cancel()
        }
    }

    public func finishQuit() {
        // A download that is cut short here puts away what has arrived, to carry on from there the next
        // time. That happens off the main thread and takes a moment, so wait for it.
        cancelCreations()
        downloader.waitForDownloadsToWindUp(timeout: 3)
    }

    /// Without an app there is no termination delegate. Once the quit reply has gone out, keep the
    /// main actor free while cancelled downloads save their progress.
    func finishQuitWithoutApp() async {
        guard onQuitUnattended == nil, isQuittingUnattended else { return }
        await waitForWorkOnMachineFiles()
        stopControlServer()
        exitAfterDownloads()
    }

    func exitAfterDownloads() {
        cancelCreations()
        DispatchQueue.global(qos: .utility).async { [downloader] in
            downloader.waitForDownloadsToWindUp(timeout: 3)
            exit(EXIT_SUCCESS)
        }
    }

    /// The user has said how to quit with machines running. From here until the app is gone nothing
    /// starts and the command-line tool is turned down: a machine that came up now, or a snapshot that
    /// began, would be cut off by the quit.
    func closeDown() {
        isClosingDown = true
        library.allowsStarting = false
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

    /// Whether a snapshot, a copy, a resize, a move or the saving of a template is under way on any
    /// machine.
    var isWorkingOnMachineFiles: Bool {
        library.machines.contains { $0.activity != nil }
    }

    /// Returns once no machine's files are being worked on. That work is short, or was called off
    /// if it wasn't, as a move and a template that is being saved are, and stopping the app in the
    /// middle of it could leave a machine half saved.
    public func waitForWorkOnMachineFiles() async {
        while isWorkingOnMachineFiles {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Returns the reason the command-line tool can't quit, or closes the start gate before asking
    /// the app to terminate. No machine can start between the check and the quit.
    public func quitUnattended(cancellingCreations: Bool) -> String? {
        // Quitting from the command line never puts up the dialog that asks what to do with machines.
        guard activeMachines.isEmpty else {
            return "Stop or suspend the running virtual machines first."
        }
        let creating = creationsInProgress
        guard creating.isEmpty || cancellingCreations else {
            let subject = creating.count == 1 ? "“\(creating[0].name)” is" : "\(creating.count) virtual machines are"
            return "\(subject) still being created. To quit anyway, use `swiftvm quit --cancel-creations`: a download carries on where it stopped the next time, an installation starts over."
        }
        if let moving = machinesBeingMoved.first {
            return "“\(moving.name)” is being moved to another folder. Wait until it is there, or call the move off in the machine's settings."
        }
        if let saving = machinesBeingSavedAsTemplates.first {
            return "“\(saving.name)” is being saved as a template. Wait until that is done."
        }
        guard !isWorkingOnMachineFiles else {
            return "A virtual machine is busy with a snapshot, a copy, a resize or a conversion of its disk. Try again in a moment."
        }
        // macOS doesn't let an app quit while one of its windows has a sheet open or a panel waits
        // for an answer, and there is nobody here to close it: what is being filled in there would
        // be lost.
        guard isShowingModal?() != true else {
            return "\(AppIdentity.current.name) has a dialog open in one of its windows. Close it first."
        }
        isQuittingUnattended = true
        library.allowsStarting = false
        onQuitUnattended?()
        return nil
    }

    /// Goes back to normal after a quit for the command-line tool was called off.
    public func cancelUnattendedQuit() {
        isQuittingUnattended = false
        isClosingDown = false
        library.allowsStarting = true
    }
}
