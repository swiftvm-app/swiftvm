import SwiftUI
import SwiftVMProtocol

extension ClientModel {
    /// The form closes immediately. Progress and failures after acceptance belong to the creation
    /// in the panel. Only a rejected request or a broken connection needs a separate message.
    func create(_ form: ControlRequest.CreateParameters, onReady: @escaping (UUID, Bool) -> Void) {
        Task {
            do {
                let response = try await connection.send(.init(command: .createFromForm, create: form))
                if let machine = response.machines.first { onReady(machine.id, form.start) }
            } catch {
                generalError = .init(title: "Couldn't create “\(form.name ?? "")”", message: error.localizedDescription)
            }
        }
    }
}

/// A typed name stays put when the selected system changes.
struct MachineName {
    var text = ""
    var hasEdited = false
    var checked: String?
    var problem: String?
    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isAvailable: Bool { !trimmed.isEmpty && checked == trimmed && problem == nil }
}

struct MachineNameField: View {
    @Binding var name: MachineName
    let suggestion: String
    @Environment(ClientModel.self) private var client

    private var taken: Set<String> {
        Set(client.machines.map { $0.name.lowercased() })
            .union(client.creations.map { $0.name.lowercased() })
            .union(client.host?.unavailableMachines.map { $0.name.lowercased() } ?? [])
    }

    var body: some View {
        TextField("Name", text: Binding(get: { name.text }, set: {
            name.hasEdited = true
            name.text = $0
        }))
        .onChange(of: suggestion, initial: true) {
            guard !name.hasEdited else { return }
            let names = taken
            var candidate = suggestion
            var counter = 2
            while names.contains(candidate.lowercased()) {
                candidate = "\(suggestion) \(counter)"
                counter += 1
            }
            name.text = candidate
        }
        .task(id: Check(value: name.trimmed, taken: taken.contains(name.trimmed.lowercased()))) {
            let value = name.trimmed
            name.checked = nil
            name.problem = nil
            guard !value.isEmpty else { return }
            do {
                let reply = try await client.connection.send(.init(command: .nameAvailable, name: value))
                guard !Task.isCancelled, name.trimmed == value else { return }
                guard let available = reply.nameAvailable else { throw ControlSocketError.invalidMessage }
                name.checked = value
                if !available { name.problem = "That name is already in use." }
            } catch {
                if !Task.isCancelled { name.problem = error.localizedDescription }
            }
        }
    }

    private struct Check: Equatable {
        let value: String
        let taken: Bool
    }
}

/// A reply only enables Create for the input it checked. SwiftUI cancels the previous task when
/// the user types again, but its socket may still deliver a reply.
struct FormValidation {
    private var checked: ControlRequest.CreateParameters?
    private(set) var problem: String?
    private(set) var usesPreparedImage = false

    func accepts(_ form: ControlRequest.CreateParameters) -> Bool {
        checked == form && problem == nil
    }

    static func check(
        _ command: ControlRequest.Command, _ form: ControlRequest.CreateParameters, using connection: DaemonConnection
    ) async -> Self {
        do {
            let reply = try await connection.send(.init(command: command, create: form))
            return Self(checked: form, usesPreparedImage: reply.usesPreparedImage == true)
        } catch {
            return Self(checked: form, problem: error.localizedDescription)
        }
    }
}
