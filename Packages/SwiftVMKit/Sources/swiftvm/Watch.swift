import Foundation
import GuestChannel
import SwiftVMProtocol
import VMControl

struct Watch {
    private var names: [UUID: String] = [:]

    static func run(_ arguments: [String]) {
        guard arguments.isEmpty || arguments == ["--json"] else { fail("Usage: swiftvm watch [--json]") }
        do {
            let (response, descriptor) = try ControlClient.commandLine.openStream(ControlRequest(command: .subscribe))
            guard let descriptor else { fail(response.error ?? "Couldn't subscribe to state changes.") }
            defer { close(descriptor) }
            var watch = Watch()
            while let line = ControlSocket.readLine(from: descriptor) {
                guard let event = try StateEvent.read(line) else { continue }
                if arguments.isEmpty {
                    try watch.show(event)
                } else {
                    // Preserve fields the host knows about even when this tool doesn't.
                    try ControlSocket.writeLine(line, to: STDOUT_FILENO)
                }
            }
            fail("The host closed the state stream.")
        } catch {
            fail(error.localizedDescription)
        }
    }

    private mutating func show(_ event: StateEvent) throws {
        switch event {
        case .snapshot(let snapshot):
            if snapshot.machines.isEmpty && snapshot.creations.isEmpty { try line("No virtual machines.") }
            for machine in snapshot.machines { try show(.machine(machine)) }
            for creation in snapshot.creations { try show(.creation(creation)) }
        case .machine(let machine):
            names[machine.id] = machine.name
            let activity = machine.activity?.label ?? machine.setupActivity
            let tools = machine.guestToolsVersion.map { "Guest tools \($0)" }
            let usage = machine.usage.map { "\(MachineUsage.percent($0.cpuPercent)) CPU  \(formatBytes($0.memoryBytes))" }
            try line(machine.name, machine.state.rawValue, activity, percent(machine.activityProgress), tools, usage)
        case .creation(let creation):
            names[creation.id] = creation.name
            try line(creation.name, creation.errorMessage == nil ? creation.status : "failed to create", percent(creation.fraction))
        case .machineRemoved(let id), .creationRemoved(let id):
            try line(names.removeValue(forKey: id) ?? id.uuidString, "removed")
        case .openWindow, .appQuit:
            break
        case .host:
            try line("Host changed")
        }
    }

    private func percent(_ fraction: Double?) -> String? {
        fraction.map { String(format: "%.0f%%", $0 * 100) }
    }

    private func line(_ fields: String?...) throws {
        let text = fields.compactMap { $0 }.map { ShownText.line($0, limit: 120) }.joined(separator: "  ")
        try ControlSocket.writeLine(Data(text.utf8), to: STDOUT_FILENO)
    }
}
