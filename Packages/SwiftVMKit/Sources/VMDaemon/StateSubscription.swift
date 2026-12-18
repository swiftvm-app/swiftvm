import Foundation
import Observation
import SwiftVMProtocol
import VMCore

struct StateCoalescer {
    enum Entity: Hashable {
        case library, host, machine(UUID), creation(UUID)
    }

    private var dirty: Set<Entity> = []

    /// Only the first change opens a window. Later changes can't push its end back.
    mutating func mark(_ entity: Entity, now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant? {
        let first = dirty.isEmpty
        dirty.insert(entity)
        return first ? now + .milliseconds(100) : nil
    }

    mutating func take() -> Set<Entity> {
        defer { dirty.removeAll() }
        return dirty
    }
}

/// One connection owns its observations and its backlog. Only the main actor reads live state.
@MainActor
final class StateSubscription {
    private typealias Entity = StateCoalescer.Entity

    private let host: MachineHost
    private let connection: Int32
    private let hangUp: any DispatchSourceRead
    private let writer = DispatchQueue(label: "SwiftVM state subscription")
    private var pendingWrites = 0
    private(set) var opensWindows = false
    private(set) var acceptsQuit = false
    private var quitReply: CheckedContinuation<Bool, Never>?
    private var changes = StateCoalescer()
    private var timer: Task<Void, Never>?
    private var machines: [UUID: VirtualMachine] = [:]
    private var creations: [UUID: MachineCreation] = [:]
    private var previous: [Entity: StateEvent] = [:]
    private var observations: [Entity: Lifetime] = [:]

    init(host: MachineHost, connection: Int32) {
        self.host = host
        self.connection = connection
        hangUp = DispatchSource.makeReadSource(fileDescriptor: connection, queue: .global())
    }

    func openWindow(_ id: UUID) -> Bool {
        guard !hangUp.isCancelled else { return false }
        send([.openWindow(id)])
        return !hangUp.isCancelled
    }

    /// A quitting app closes its subscription. A sheet can prevent that, and a stalled
    /// subscriber mustn't keep the daemon locked against new work indefinitely.
    func requestQuit() async -> Bool {
        guard !hangUp.isCancelled else { return true }
        return await withCheckedContinuation { reply in
            quitReply = reply
            let deadline = DispatchTime.now() + 2
            send([.appQuit(deadline: deadline.uptimeNanoseconds)])
            DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
                self?.quitReply?.resume(returning: false)
                self?.quitReply = nil
            }
        }
    }

    func run(features: [String]) async {
        opensWindows = features.contains(ProtocolHello.openWindow)
        acceptsQuit = features.contains(ProtocolHello.appQuit)
        await withCheckedContinuation { done in
            // A subscriber sends nothing after its request. EOF or further input ends the stream.
            hangUp.setEventHandler { @Sendable [weak hangUp] in hangUp?.cancel() }
            hangUp.setCancelHandler { @Sendable [connection, writer] in
                // Interrupt a stuck write and drain the queue before ControlServer closes the descriptor.
                shutdown(connection, SHUT_RDWR)
                writer.async { done.resume() }
            }
            hangUp.resume()
            let (machines, creations) = members()
            let snapshot = StateEvent.Snapshot(
                machines: machines.map { machineSnapshot($0) },
                creations: creations.map { creationSnapshot($0) },
                host: hostSnapshot()
            )
            send([.snapshot(snapshot)])
            if opensWindows || acceptsQuit { host.appClients.add(self) }
        }
        host.appClients.remove(self)
        quitReply?.resume(returning: true)
        quitReply = nil
        timer?.cancel()
        for lifetime in observations.values { lifetime.ended = true }
    }

    /// Reading this flag alongside the entity lets removal or disconnect retire even an observation
    /// whose other properties will never change again.
    @MainActor @Observable fileprivate final class Lifetime {
        var ended = false
    }

    private func observe<Value>(_ entity: Entity, _ read: () -> Value) -> Value {
        let lifetime = Lifetime()
        observations.updateValue(lifetime, forKey: entity)?.ended = true
        return withObservationTracking {
            _ = lifetime.ended
            return read()
        } onChange: { [weak self, weak lifetime] in
            Task { @MainActor in
                guard let lifetime, !lifetime.ended else { return }
                self?.mark(entity)
            }
        }
    }

    /// Rebuild each dirty snapshot at most once per 100 ms. Nothing wakes while the library is idle.
    private func mark(_ entity: Entity) {
        guard let deadline = changes.mark(entity) else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline) } catch { return }
            self?.flush()
        }
    }

    private func members() -> ([VirtualMachine], [MachineCreation]) {
        let (current, pending) = observe(.library) { (host.library.machines, host.creations) }
        machines = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        creations = Dictionary(uniqueKeysWithValues: pending.map { ($0.id, $0) })
        return (current, pending)
    }

    private func machineSnapshot(_ machine: VirtualMachine) -> MachineSnapshot {
        let key = Entity.machine(machine.id)
        let value = observe(key) { host.snapshot(of: machine) }
        previous[key] = .machine(value)
        return value
    }

    private func creationSnapshot(_ creation: MachineCreation) -> CreationSnapshot {
        let key = Entity.creation(creation.id)
        let value = observe(key) { host.snapshot(of: creation) }
        previous[key] = .creation(value)
        return value
    }

    private func hostSnapshot() -> HostSnapshot {
        let value = observe(.host) { host.hostSnapshot() }
        previous[.host] = .host(value)
        return value
    }

    private func flush() {
        var dirty = changes.take()
        if dirty.remove(.library) != nil {
            let oldMachines = machines
            let oldCreations = creations
            let (current, pending) = members()
            // A reload can replace a live object without changing its ID.
            for machine in current where oldMachines[machine.id] !== machine { dirty.insert(.machine(machine.id)) }
            for creation in pending where oldCreations[creation.id] !== creation { dirty.insert(.creation(creation.id)) }
            for id in oldMachines.keys where machines[id] == nil { dirty.insert(.machine(id)) }
            for id in oldCreations.keys where creations[id] == nil { dirty.insert(.creation(id)) }
        }

        var events: [StateEvent] = []
        for entity in dirty {
            let old = previous[entity]
            let event: StateEvent
            switch entity {
            case .machine(let id):
                if let machine = machines[id] {
                    event = .machine(machineSnapshot(machine))
                } else {
                    remove(entity)
                    event = .machineRemoved(id)
                }
            case .creation(let id):
                if let creation = creations[id] {
                    event = .creation(creationSnapshot(creation))
                } else {
                    remove(entity)
                    event = .creationRemoved(id)
                }
            case .host:
                event = .host(hostSnapshot())
            case .library:
                continue
            }
            // Shared inputs such as relay statuses can invalidate several machines at once.
            if event != old { events.append(event) }
        }
        if !events.isEmpty { send(events) }
    }

    private func remove(_ entity: Entity) {
        observations.removeValue(forKey: entity)?.ended = true
        previous[entity] = nil
    }

    private func send(_ events: [StateEvent]) {
        // Bound the queue before encoding. A client eight batches behind needs a new snapshot.
        guard pendingWrites < 8 else { hangUp.cancel(); return }
        pendingWrites += 1
        writer.async { [weak self, connection, hangUp] in
            let encoder = JSONEncoder()
            do {
                for event in events {
                    guard !hangUp.isCancelled else { return }
                    try ControlSocket.writeLine(encoder.encode(event), to: connection)
                }
                Task { @MainActor in self?.pendingWrites -= 1 }
            } catch {
                hangUp.cancel()
            }
        }
    }
}
