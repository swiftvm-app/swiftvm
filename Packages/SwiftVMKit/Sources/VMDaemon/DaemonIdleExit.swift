import Observation
import Synchronization

struct DaemonIdleExit {
    private var connections = 0
    private var hostIsIdle = false
    private(set) var deadline: ContinuousClock.Instant?

    mutating func connectionChanged(opened: Bool, now: ContinuousClock.Instant = .now) {
        connections += opened ? 1 : -1
        updateDeadline(now)
    }

    mutating func hostChanged(active: Bool, creating: Bool, workingOnFiles: Bool, now: ContinuousClock.Instant = .now) {
        hostIsIdle = !active && !creating && !workingOnFiles
        updateDeadline(now)
    }

    private mutating func updateDeadline(_ now: ContinuousClock.Instant) {
        deadline = hostIsIdle && connections == 0 ? deadline ?? now + .seconds(300) : nil
    }
}

@MainActor
final class DaemonIdleMonitor {
    private let host: MachineHost
    // Accept and close run off the main thread. Even a connection that ends before the main
    // actor runs again must invalidate the old deadline.
    private nonisolated let idle = Mutex(DaemonIdleExit())
    private var timer: Task<Void, Never>?
    /// When the daemon exits, unless something comes up.
    var deadline: ContinuousClock.Instant? { idle.withLock { $0.deadline } }

    init(host: MachineHost) {
        self.host = host
    }

    nonisolated func connectionChanged(opened: Bool) {
        idle.withLock { $0.connectionChanged(opened: opened) }
        Task { @MainActor in armTimer() }
    }

    /// Scan machines and creations once per change of state or file activity. Connections cost
    /// one counter update at each end. Only a full five minutes of idle time wakes the timer.
    func observeHost() {
        withObservationTracking {
            // A repository that was added is asked about for as long as it is there.
            let active = !host.activeMachines.isEmpty || host.runners.isServing
            let creating = !host.creationsInProgress.isEmpty
            let working = host.isWorkingOnMachineFiles
            idle.withLock { $0.hostChanged(active: active, creating: creating, workingOnFiles: working) }
        } onChange: {
            Task { @MainActor in self.observeHost() }
        }
        armTimer()
    }

    private func armTimer() {
        timer?.cancel()
        guard let deadline else { return }
        timer = Task {
            do { try await Task.sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, self.deadline == deadline,
                  !host.isClosingDown, !host.isQuittingUnattended,
                  host.quitUnattended(cancellingCreations: false) == nil else { return }
            await host.finishQuitWithoutApp()
        }
    }
}
