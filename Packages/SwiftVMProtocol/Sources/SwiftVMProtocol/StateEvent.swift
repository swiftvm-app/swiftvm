import Foundation

/// A snapshot establishes library order. Later events replace or remove one entity at a time.
public enum StateEvent: Codable, Sendable, Equatable {
    case snapshot(Snapshot)
    case machine(MachineSnapshot)
    case machineRemoved(UUID)
    case creation(CreationSnapshot)
    case creationRemoved(UUID)
    case host(HostSnapshot)
    case openWindow(UUID)
    case appQuit(deadline: UInt64)

    public struct Snapshot: Codable, Sendable, Equatable {
        public let machines: [MachineSnapshot]
        public let creations: [CreationSnapshot]
        public let host: HostSnapshot

        private enum CodingKeys: String, CodingKey {
            case machines, creations, host
        }

        public init(machines: [MachineSnapshot], creations: [CreationSnapshot], host: HostSnapshot) {
            self.machines = machines
            self.creations = creations
            self.host = host
        }
    }

    private enum CodingKeys: String, CodingKey {
        case event, payload
    }

    private enum Event: String, Codable {
        case snapshot, machine, machineRemoved, creation, creationRemoved, host, openWindow, appQuit
    }

    /// Skip a kind added by a newer host. A malformed event of a known kind still breaks the stream.
    public static func read(_ line: Data) throws -> StateEvent? {
        try JSONDecoder().decode(StreamEvent.self, from: line).value
    }

    private struct StreamEvent: Decodable {
        let value: StateEvent?

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let kind = try c.decode(String.self, forKey: .event)
            value = Event(rawValue: kind) == nil ? nil : try StateEvent(from: decoder)
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Event.self, forKey: .event) {
        case .snapshot: self = .snapshot(try c.decode(Snapshot.self, forKey: .payload))
        case .machine: self = .machine(try c.decode(MachineSnapshot.self, forKey: .payload))
        case .machineRemoved: self = .machineRemoved(try c.decode(UUID.self, forKey: .payload))
        case .creation: self = .creation(try c.decode(CreationSnapshot.self, forKey: .payload))
        case .creationRemoved: self = .creationRemoved(try c.decode(UUID.self, forKey: .payload))
        case .appQuit: self = .appQuit(deadline: try c.decode(UInt64.self, forKey: .payload))
        case .openWindow: self = .openWindow(try c.decode(UUID.self, forKey: .payload))
        case .host: self = .host(try c.decode(HostSnapshot.self, forKey: .payload))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .snapshot(let snapshot):
            try c.encode(Event.snapshot, forKey: .event)
            try c.encode(snapshot, forKey: .payload)
        case .machine(let machine):
            try c.encode(Event.machine, forKey: .event)
            try c.encode(machine, forKey: .payload)
        case .machineRemoved(let id):
            try c.encode(Event.machineRemoved, forKey: .event)
            try c.encode(id, forKey: .payload)
        case .creation(let creation):
            try c.encode(Event.creation, forKey: .event)
            try c.encode(creation, forKey: .payload)
        case .creationRemoved(let id):
            try c.encode(Event.creationRemoved, forKey: .event)
            try c.encode(id, forKey: .payload)
        case .appQuit(let deadline):
            try c.encode(Event.appQuit, forKey: .event)
            try c.encode(deadline, forKey: .payload)
        case .openWindow(let id):
            try c.encode(Event.openWindow, forKey: .event)
            try c.encode(id, forKey: .payload)
        case .host(let host):
            try c.encode(Event.host, forKey: .event)
            try c.encode(host, forKey: .payload)
        }
    }
}
