import SwiftUI
import SwiftVMProtocol

/// The repositories whose GitHub Actions jobs run on this Mac in the background.
struct RunnersSettingsSection: View {
    let runners: RunnerSnapshot

    @Environment(ClientModel.self) private var client
    @State private var form: RunnerForm?
    @State private var repositoryToRemove: RunnerSnapshot.Repository?
    @State private var problem: String?

    var body: some View {
        Section {
            ForEach(runners.repositories) { repository in
                RunnerRow(repository: repository) {
                    form = RunnerForm(editing: repository.settings)
                } remove: {
                    repositoryToRemove = repository
                }
            }
            HStack {
                if runners.repositories.isEmpty {
                    Text("No repositories")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Add…") { form = RunnerForm(templates: client.host?.templates.map(\.template) ?? []) }
            }
        } header: {
            Text("Repositories")
        } footer: {
            if let problem = problem ?? runners.problem {
                Text(problem).foregroundStyle(.red)
            } else {
                Text("Each job runs in a new copy of a template, which is deleted afterwards. SwiftVM starts when you log in for as long as a repository is listed here.")
            }
        }
        .onAppear { client.perform(.init(command: .templates), failure: "Couldn't load templates") }
        .sheet(item: $form) { form in
            RunnerFormView(form: form)
        }
        .confirmationDialog(
            "Remove “\(repositoryToRemove?.settings.name ?? "")”?",
            isPresented: Binding(get: { repositoryToRemove != nil }, set: { if !$0 { repositoryToRemove = nil } }),
            presenting: repositoryToRemove
        ) { repository in
            Button("Remove", role: .destructive) { remove(repository) }
        } message: { _ in
            Text("Its jobs no longer run on this Mac. One that is running finishes first. The token for the repository is deleted from your keychain.")
        }
    }

    private func remove(_ repository: RunnerSnapshot.Repository) {
        problem = nil
        let request = RunnerRequest(repositories: [RunnerRepository(name: repository.settings.name, templates: [:])])
        Task {
            do {
                _ = try await client.connection.send(ControlRequest(command: .removeRunner, runner: request))
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// A repository, what it is doing, and what is wrong with it.
private struct RunnerRow: View {
    let repository: RunnerSnapshot.Repository
    let edit: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(repository.settings.name)
                Group {
                    Text(repository.state)
                    ForEach(repository.waiting, id: \.self) { Text($0) }
                    if let heldBack = repository.heldBack {
                        Text(heldBack.explanation)
                    }
                }
                .foregroundStyle(.secondary)
                ForEach(repository.problems, id: \.self) { problem in
                    Text(problem).foregroundStyle(.red)
                }
                .textSelection(.enabled)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if !repository.isRemoved {
                Button("Edit…", action: edit)
                    .accessibilityLabel("Edit \(repository.settings.name)")
                Button("Remove…", action: remove)
                    .accessibilityLabel("Remove \(repository.settings.name)")
            }
        }
    }

    private var color: Color {
        if !repository.problems.isEmpty { return .red }
        return repository.jobs.isEmpty ? .secondary : .green
    }
}

extension RunnerSnapshot.Repository {
    /// What it is doing, in a line.
    var state: String {
        var parts = jobs.map { $0.isRunning ? "Running “\($0.name)” in \($0.copy)" : "Starting \($0.copy) for “\($0.name)”" }
        if queuedJobs > 0 { parts.append(queuedJobs == 1 ? "One job waits" : "\(queuedJobs) jobs wait") }
        if isRemoved { parts.append("Removed once its last job is over") }
        guard parts.isEmpty else { return parts.joined(separator: " · ") }
        return problems.isEmpty ? "Waiting for jobs" : "Needs your attention"
    }
}

extension RunnerSnapshot.HeldBack {
    /// Names the setting by what it is called in this window.
    var explanation: String {
        let setting = option == "--workflow" ? "Workflow files" : "Run jobs from forks"
        return "“\(job)” was held back \(date.formatted(date: .abbreviated, time: .shortened)): \(reason). The setting is “\(setting)”."
    }
}

/// What is typed and chosen to add a repository, or to change one that is there.
nonisolated struct RunnerForm: Identifiable, Equatable {
    let id = UUID()
    /// The name can't be changed then, and the token can stay as it is.
    let isEditing: Bool
    var name = ""
    /// The template of each system that has one, by name.
    var templates: [GuestFamily: String] = [:]
    var allowsForks = false
    var workflows = ""
    var token = ""
    /// The workflow files that are saved. A name may have a comma in it, so they go back as they are unless
    /// someone changes how they are shown.
    private var savedWorkflows: [String] = []

    /// A new one starts with the templates that the command line would use too.
    init(templates: [VMTemplate]) {
        isEditing = false
        for family in GuestFamily.allCases {
            self.templates[family] = templates.first {
                $0.configuration.os.family == family && $0.name.lowercased() == "runner-\(family.rawValue.lowercased())"
            }?.name
        }
    }

    init(editing settings: RunnerRepository) {
        isEditing = true
        name = settings.name
        for family in GuestFamily.allCases { templates[family] = settings.templates[family.rawValue] }
        allowsForks = settings.allowsForks
        savedWorkflows = settings.workflows
        workflows = Self.shown(settings.workflows)
    }

    private static func shown(_ workflows: [String]) -> String {
        workflows.map { String($0.split(separator: "/").last ?? "") }.joined(separator: ", ")
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var trimmedToken: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var workflowFiles: [String] {
        guard workflows != Self.shown(savedWorkflows) else { return savedWorkflows }
        return workflows.split { $0 == "," || $0.isNewline }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// What is wrong with what was typed. What is only missing keeps `request` from being there.
    var problem: String? {
        // A name that is still being typed isn't wrong yet.
        let isNameTyped = (trimmedName.contains("/") && !trimmedName.hasSuffix("/")) || !trimmedToken.isEmpty
        if !trimmedName.isEmpty, isNameTyped, !RunnerRepository.isValidName(trimmedName) {
            return "Name the repository as owner/repo."
        }
        if let file = workflowFiles.first(where: { RunnerRepository.workflowPath($0) == nil }) {
            return "“\(file)” isn't a workflow file. Name one such as ci.yml."
        }
        return nil
    }

    /// What to send, once everything is there.
    var request: RunnerRequest? {
        guard problem == nil, RunnerRepository.isValidName(trimmedName), !templates.isEmpty, isEditing || !trimmedToken.isEmpty else { return nil }
        let repository = RunnerRepository(
            name: trimmedName, templates: Dictionary(uniqueKeysWithValues: templates.map { ($0.key.rawValue, $0.value) }),
            allowsForks: allowsForks, workflows: workflowFiles.compactMap(RunnerRepository.workflowPath)
        )
        return RunnerRequest(repositories: [repository], token: trimmedToken.isEmpty ? nil : trimmedToken)
    }

    /// GitHub's page with the approval of workflows from forks, once the repository is named.
    var approvalSettings: URL? {
        RunnerRepository.isValidName(trimmedName) ? URL(string: "https://github.com/\(trimmedName)/settings/actions") : nil
    }
}

private struct RunnerFormView: View {
    @State var form: RunnerForm

    @Environment(ClientModel.self) private var client
    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if form.isEditing {
                        LabeledContent("Repository", value: form.name)
                    } else {
                        TextField("Repository", text: $form.name, prompt: Text("owner/repo"))
                    }
                    SecureField("Token", text: $form.token, prompt: Text(form.isEditing ? "Unchanged" : "Required"))
                } header: {
                    Text("GitHub")
                } footer: {
                    Text("The token needs Administration (write) and Actions (read) on this repository. It is kept in your login keychain and never enters a virtual machine. [Make a token on GitHub](https://github.com/settings/personal-access-tokens/new)")
                }
                Section {
                    ForEach(GuestFamily.allCases, id: \.self, content: templatePicker)
                } header: {
                    Text("Templates")
                } footer: {
                    Text("A job asks for a system with “runs-on: swiftvm-linux”, “swiftvm-macos” or “swiftvm-windows”. It can read everything in the template, so keep passwords and keys out of it.")
                }
                Section {
                    Toggle("Run jobs from forks", isOn: $form.allowsForks)
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Anyone who can open a pull request can then run code in the copy, which reaches your home network. To decide run by run, have GitHub ask for your approval first.")
                        if let settings = form.approvalSettings {
                            Link("Approval settings on GitHub", destination: settings)
                        }
                    }
                }
                Section {
                    TextField("Workflow files", text: $form.workflows, prompt: Text("All"))
                } footer: {
                    Text("Runs only the jobs of these files, such as “ci.yml, release.yml”.")
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)

            Divider()
            HStack {
                if let problem = form.problem ?? failure {
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if isSaving { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(form.isEditing ? "Save" : "Add", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(form.request == nil || isSaving)
            }
            .padding(16)
        }
        .frame(width: 480, height: 560)
        .onChange(of: form) { failure = nil }
    }

    private func templatePicker(for family: GuestFamily) -> some View {
        let names = (client.host?.templates.map(\.template) ?? []).filter { $0.configuration.os.family == family }.map(\.name)
        return Picker(family.displayName, selection: $form.templates[family]) {
            Text("None").tag(String?.none)
            // One that was deleted, or that the command line was given by its UUID, stays until another is chosen.
            if let chosen = form.templates[family], !names.contains(chosen) {
                Text(chosen).tag(String?.some(chosen))
            }
            ForEach(names, id: \.self) { Text($0).tag(String?.some($0)) }
        }
    }

    private func save() {
        guard let request = form.request else { return }
        isSaving = true
        failure = nil
        Task {
            do {
                _ = try await client.connection.send(ControlRequest(command: .addRunner, runner: request))
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
            isSaving = false
        }
    }
}
