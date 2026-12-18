import Foundation
import Observation
import SwiftVMProtocol

@MainActor @Observable
final class ClientModel {
    let connection = DaemonConnection()
    private(set) var machines: [MachineSnapshot] = []
    private(set) var creations: [CreationSnapshot] = []
    private(set) var host: HostSnapshot?
    var connectionError: VMErrorInfo?
    /// Request failures belong to this client. Replacing a snapshot mustn't erase them.
    var generalError: VMErrorInfo?
    var templateError: VMErrorInfo?
    var machineErrors: [UUID: VMErrorInfo] = [:]
    @ObservationIgnored private var retryDelay = Duration.seconds(1)

    func machine(id: UUID) -> MachineSnapshot? {
        machines.first { $0.id == id }
    }

    func connect() async {
        while !Task.isCancelled {
            do {
                var needsSnapshot = true
                for try await event in try await connection.subscribe() {
                    if needsSnapshot {
                        guard case .snapshot = event else { throw ControlSocketError.invalidMessage }
                        needsSnapshot = false
                    }
                    apply(event)
                }
                return
            } catch {
                guard !Task.isCancelled else { return }
                let delay = disconnected(error)
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    /// Only a disconnect schedules another connection. Double the wait up to 30 seconds until
    /// a fresh snapshot accounts for any changes missed while the daemon was unreachable.
    func disconnected(_ error: any Error) -> Duration {
        // Acknowledging the outage silences its retries until a fresh snapshot arrives.
        if retryDelay == .seconds(1) {
            connectionError = VMErrorInfo(title: "Can't reach the SwiftVM daemon", message: error.localizedDescription)
        }
        defer { retryDelay = min(retryDelay * 2, .seconds(30)) }
        return retryDelay
    }

    func apply(_ event: StateEvent) {
        switch event {
        case .snapshot(let snapshot):
            machines = snapshot.machines
            if !machineErrors.isEmpty {
                let present = Set(machines.map(\.id))
                machineErrors = machineErrors.filter { present.contains($0.key) }
            }
            creations = snapshot.creations
            host = snapshot.host
            connectionError = nil
            retryDelay = .seconds(1)
        case .machine(let machine):
            if let index = machines.firstIndex(where: { $0.id == machine.id }) {
                machines[index] = machine
            } else {
                machines.append(machine)
            }
        case .machineRemoved(let id):
            machines.removeAll { $0.id == id }
            machineErrors[id] = nil
        case .creation(let creation):
            if let index = creations.firstIndex(where: { $0.id == creation.id }) {
                creations[index] = creation
            } else {
                creations.append(creation)
            }
        case .creationRemoved(let id):
            creations.removeAll { $0.id == id }
        case .host(let host):
            self.host = host
        }
    }
}
