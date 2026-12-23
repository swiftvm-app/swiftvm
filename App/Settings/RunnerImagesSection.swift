import SwiftUI
import SwiftVMProtocol

/// The templates that SwiftVM builds for GitHub jobs.
struct RunnerImagesSection: View {
    let images: [RunnerSnapshot.Image]

    @Environment(ClientModel.self) private var client
    @State private var familyToBuild: GuestFamily?
    @State private var problem: String?

    private static let families: [GuestFamily] = [.linux]

    var body: some View {
        Section {
            ForEach(Self.families, id: \.self, content: row)
        } header: {
            Text("Images")
        } footer: {
            if let problem {
                Text(problem).foregroundStyle(.red)
            } else {
                Text("Templates that SwiftVM sets up for jobs, with common tools. Build one again from time to time to bring its system up to date.")
            }
        }
        .confirmationDialog(
            "\(isBuilt(familyToBuild) ? "Rebuild" : "Build") the \(familyToBuild?.displayName ?? "") image?",
            isPresented: Binding(get: { familyToBuild != nil }, set: { if !$0 { familyToBuild = nil } }),
            presenting: familyToBuild
        ) { family in
            Button(isBuilt(family) ? "Rebuild" : "Build") { build(family) }
        } message: { family in
            Text(explanation(of: family))
        }
    }

    private func row(for family: GuestFamily) -> some View {
        let image = images.first { $0.system == family.rawValue }
        let isBuilding = image.map { $0.problem == nil } ?? false
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(name(of: family))
                Group {
                    if let problem = image?.problem {
                        Text(problem).foregroundStyle(.red)
                    } else {
                        Text(image.map(progress) ?? (isBuilt(family) ? "Ready" : "Not built")).foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if isBuilding {
                ProgressView().controlSize(.small)
            } else {
                Button(isBuilt(family) ? "Rebuild…" : "Build…") { familyToBuild = family }
                    .accessibilityLabel("\(isBuilt(family) ? "Rebuild" : "Build") \(name(of: family))")
            }
        }
    }

    private func name(of family: GuestFamily) -> String { "runner-\(family.rawValue.lowercased())" }

    private func isBuilt(_ family: GuestFamily?) -> Bool {
        guard let family else { return false }
        return client.host?.templates.contains { $0.template.name.lowercased() == name(of: family) } == true
    }

    /// While its machine is being created, that says how far it is.
    private func progress(of image: RunnerSnapshot.Image) -> String {
        guard let creation = client.creations.first(where: { $0.name == image.machine }) else { return image.step }
        return creation.status + (creation.fraction.map { " \($0.formatted(.percent.precision(.fractionLength(0))))" } ?? "")
    }

    private func explanation(of family: GuestFamily) -> String {
        let contents = "It has Ubuntu 24.04 with Docker and common tools, and takes about 5 GB."
        let rest = "It is made in a machine named “\(name(of: family))-image”. Deleting that machine calls it off."
        guard isBuilt(family) else { return "\(contents) \(rest)" }
        return "\(contents) \(rest) Jobs go on in the image there is until the new one takes its place."
    }

    private func build(_ family: GuestFamily) {
        problem = nil
        let image = RunnerImageRequest(system: family.rawValue, replaces: isBuilt(family))
        Task {
            do {
                _ = try await client.connection.send(ControlRequest(command: .makeRunnerImage, runner: RunnerRequest(repositories: [], image: image)))
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
