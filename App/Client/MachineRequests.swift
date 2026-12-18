import Foundation
import SwiftVMProtocol

extension ClientModel {
    func addMachine(at url: URL) async -> UUID? {
        do {
            let response = try await connection.send(.init(command: .addMachine, location: url.path))
            guard let machine = response.machines.first else { throw ControlSocketError.invalidMessage }
            return machine.id
        } catch {
            generalError = VMErrorInfo(title: "Couldn't open “\(url.lastPathComponent)”", message: error.localizedDescription)
            return nil
        }
    }

    /// Commands without a form of their own report failures in the machine window or the panel.
    func perform(_ command: ControlRequest.Command, on machine: MachineSnapshot) {
        let title = switch command {
        case .clone: "Couldn't duplicate “\(machine.name)”"
        case .snapshot: "Couldn't take a snapshot of “\(machine.name)”"
        case .restartAtWindowSize: "Couldn't save the new screen size"
        default: "Couldn't complete the request for “\(machine.name)”"
        }
        perform(.init(command: command, machine: machine.id.uuidString), failure: title)
    }

    func perform(_ request: ControlRequest, failure title: String) {
        Task {
            do {
                _ = try await connection.send(request)
            } catch {
                report(VMErrorInfo(title: title, message: error.localizedDescription), for: request.machine.flatMap(UUID.init(uuidString:)))
            }
        }
    }

    func report(_ problem: VMErrorInfo, for id: UUID? = nil) {
        if let id, machine(id: id) != nil {
            machineErrors[id] = problem
        } else {
            generalError = problem
        }
    }

    /// Keep a newer error, even if it arrived while the user was answering the alert.
    func dismiss(_ info: VMErrorInfo, for id: UUID? = nil) {
        if let id, machineErrors[id]?.id == info.id {
            machineErrors[id] = nil
        } else if generalError?.id == info.id {
            generalError = nil
        } else if templateError?.id == info.id {
            templateError = nil
        } else if connectionError?.id == info.id {
            connectionError = nil
        } else if id.flatMap(machine(id:))?.message?.id == info.id
                    || host?.generalError?.id == info.id || host?.templateProblem?.id == info.id {
            perform(.init(command: .dismissMessage, machine: id?.uuidString, messageID: info.id), failure: "Couldn't dismiss the message")
        }
    }

    /// A machine started since the question was asked mustn't keep the others from being deleted.
    func delete(_ machines: [MachineSnapshot], permanently: Bool) async {
        var problems: [String] = []
        for machine in machines {
            do {
                _ = try await connection.send(.init(command: .delete, machine: machine.id.uuidString, deletePermanently: permanently))
            } catch {
                if machines.count == 1 {
                    generalError = VMErrorInfo(title: "Couldn't delete “\(machine.name)”", message: error.localizedDescription)
                    return
                }
                problems.append("“\(machine.name)”: \(error.localizedDescription)")
            }
        }
        guard !problems.isEmpty else { return }
        generalError = VMErrorInfo(
            title: problems.count == 1 ? "Couldn't delete a virtual machine" : "Couldn't delete \(problems.count) virtual machines",
            message: problems.joined(separator: "\n")
        )
    }
}
