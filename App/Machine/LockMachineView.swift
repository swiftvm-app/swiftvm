import SwiftUI
import SwiftVMProtocol

/// The popover that locks a machine's guest against this Mac, or unlocks it with the password of an
/// account that administers the guest.
struct LockMachineView: View {
    @Environment(ClientModel.self) private var client
    let machine: MachineSnapshot

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    /// Why the last attempt didn't work, in the guest's words or this Mac's.
    @State private var problem: String?
    @State private var isWorking = false

    private var isLocked: Bool { machine.isLocked }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isLocked ? "Unlock Virtual Machine" : "Lock Virtual Machine")
                .font(.headline)

            Text(note)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if isLocked {
                SecureField("Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(change)
            }

            if let problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if isWorking {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isLocked ? "Unlock" : "Lock", action: change)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || (isLocked && password.isEmpty))
            }
        }
        .padding(16)
        .frame(width: 400)
    }

    private var note: String {
        if isLocked {
            let account = machine.configuration.ssh.user
            return account.isEmpty
                ? "Give the password of the account logged in at the guest's screen. The account has to administer the guest."
                : "Give the password of “\(account)”, which has to administer the guest."
        }
        return """
            The guest tools stop taking commands from this Mac, swiftvm control can't use its screen, \
            mouse or keyboard, and SSH asks for the account's password. You keep using the virtual \
            machine's window as before. Unlocking takes the password of an account that administers the guest.

            The virtual machine's disk and saved memory stay readable on this Mac. Keep private files \
            encrypted inside the guest, and don't suspend it or take snapshots of its memory.
            """
    }

    private func change() {
        guard !isWorking, !isLocked || !password.isEmpty else { return }
        isWorking = true
        problem = nil
        Task {
            defer { isWorking = false }
            do {
                _ = try await client.connection.send(.init(
                    command: .lock, machine: machine.id.uuidString, password: isLocked ? password : nil, isOn: !isLocked
                ))
                dismiss()
            } catch {
                password = ""
                problem = error.localizedDescription
            }
        }
    }
}
