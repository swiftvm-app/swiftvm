import SwiftUI
import SwiftVMProtocol

/// What the New Virtual Machine form starts with.
struct NewMachineRequest: Identifiable {
    enum Source {
        /// No file. The form opens for the kind of system that was made last.
        case unspecified
        /// An installer disc image, for example one that was dropped on the window: Linux's, or Windows'.
        case installerDisc(URL)
        /// A macOS restore image (IPSW).
        case restoreImage(URL)
    }

    let id = UUID()
    var source = Source.unspecified

    /// The request for a file dropped on the window, or `nil` if a machine can't be made from it.
    init?(droppedFile url: URL) {
        switch url.pathExtension.lowercased() {
        case "iso": source = .installerDisc(url)
        case "ipsw": source = .restoreImage(url)
        default: return nil
        }
    }

    init() {}
}

/// What a new machine is made from: a system to install, or one of the templates.
enum NewMachineSource: Hashable {
    case system(GuestFamily)
    case template
}

/// The form that creates a new virtual machine, shown in the New Virtual Machine window.
struct NewMachineView: View {
    /// Called when the new machine is in the library; the flag says whether to start it right away.
    let onReady: (UUID, Bool) -> Void

    @Environment(ClientModel.self) private var client
    @State private var detectingDisc = false
    @State private var detectionProblem: String?

    /// The kinds of system a machine can be made for, in the order they are offered.
    static let families: [GuestFamily] = [.macOS, .linux, .windows]
    private static let familyKey = "newMachineFamily"

    /// The kind of system that was picked here last, which the window opens on the next time.
    @AppStorage(Self.familyKey) private var preferredFamily = GuestFamily.linux
    @State private var family: GuestFamily
    @AppStorage("newMachineMode") private var preferredMode = NewMachineMode.simple
    /// A dropped installer opens Advanced without changing the saved preference.
    @State private var requestedMode: NewMachineMode?
    /// The machine is made from a template, instead of a system that is installed.
    @State private var isFromTemplate = false
    /// The file the form was opened for.
    private let source: NewMachineRequest.Source

    init(request: NewMachineRequest = NewMachineRequest(), onReady: @escaping (UUID, Bool) -> Void) {
        self.onReady = onReady
        source = request.source
        _preferredMode = AppStorage(wrappedValue: UserDefaults.standard.string(forKey: "newLinuxMachineMode")
            .flatMap(NewMachineMode.init(rawValue:)) ?? .simple, "newMachineMode")
        switch request.source {
        case .unspecified: _requestedMode = State(initialValue: nil)
        case .installerDisc, .restoreImage: _requestedMode = State(initialValue: .advanced)
        }
        switch request.source {
        case .unspecified:
            // What is remembered may be from a build that could make what this one can't.
            let remembered = UserDefaults.standard.string(forKey: Self.familyKey).flatMap(GuestFamily.init(rawValue:))
            _family = State(initialValue: remembered.flatMap { Self.families.contains($0) ? $0 : nil } ?? .linux)
        case .installerDisc:
            _family = State(initialValue: .linux)
            _detectingDisc = State(initialValue: true)
        case .restoreImage: _family = State(initialValue: .macOS)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if detectingDisc || client.host == nil {
                ProgressView().frame(height: mode.formHeight)
            } else if let detectionProblem {
                Text(detectionProblem).foregroundStyle(.red).frame(height: mode.formHeight)
            } else if isFromTemplate {
                TemplateSourceForm(source: sourceBinding, mode: modeBinding, onReady: onReady)
            } else if let host = client.host, let defaults = host.recommendations.first(where: { $0.family == family }) {
                switch family {
                case .macOS:
                    MacMachineForm(source: sourceBinding, mode: modeBinding, host: host, initialImage: initialImage,
                                   onReady: onReady, settings: .init(defaults: defaults))
                case .linux:
                    LinuxMachineForm(source: sourceBinding, mode: modeBinding, host: host, defaults: defaults,
                                     initialDisc: initialDisc, onReady: onReady)
                case .windows:
                    WindowsMachineForm(source: sourceBinding, mode: modeBinding, host: host, initialDisc: initialDisc,
                                       onReady: onReady, settings: .init(defaults: defaults))
                }
            }
        }
        .frame(width: 600)
        .task {
            guard detectingDisc, let initialDisc else { return }
            do {
                let reply = try await client.connection.send(.init(command: .detectWindowsISO, location: initialDisc.path))
                guard let windows = reply.looksLikeWindows else { throw ControlSocketError.invalidMessage }
                family = windows ? .windows : .linux
            } catch {
                detectionProblem = error.localizedDescription
            }
            detectingDisc = false
        }
    }

    /// A file the form was opened for doesn't change what the window opens on the next time. Picking
    /// a system by hand does. A template is picked for the one machine.
    private var sourceBinding: Binding<NewMachineSource> {
        Binding(get: { isFromTemplate ? .template : .system(family) }, set: { newValue in
            switch newValue {
            case .system(let newFamily):
                guard Self.families.contains(newFamily) else { return }
                isFromTemplate = false
                family = newFamily
                preferredFamily = newFamily
            case .template:
                isFromTemplate = true
            }
        })
    }

    private var mode: NewMachineMode { requestedMode ?? preferredMode }

    private var modeBinding: Binding<NewMachineMode> {
        Binding(get: { mode }, set: { newValue in
            requestedMode = nil
            preferredMode = newValue
        })
    }

    private var initialDisc: URL? {
        if case .installerDisc(let url) = source { return url }
        return nil
    }

    private var initialImage: URL? {
        if case .restoreImage(let url) = source { return url }
        return nil
    }
}

// MARK: - What the forms share

/// A normal form row, shared by every source, including the empty template form.
struct NewMachineSourcePicker: View {
    @Binding var selection: NewMachineSource

    var body: some View {
        Picker("Type", selection: $selection) {
            ForEach(NewMachineView.families, id: \.self) { family in
                Text(family.displayName).tag(NewMachineSource.system(family))
            }
            Text("Template").tag(NewMachineSource.template)
        }
        .pickerStyle(.menu)
    }
}

/// Expands extra settings below the essentials without moving or replacing them.
struct NewMachineAdvancedToggle: View {
    @Binding var selection: NewMachineMode
    let summary: String

    var body: some View {
        Section {
            Toggle("Advanced", isOn: Binding(
                get: { selection == .advanced },
                set: { selection = $0 ? .advanced : .simple }
            ))
            .toggleStyle(.checkbox)
        } footer: {
            Text(summary)
        }
    }
}

/// The row that says where the new machine is kept and lets another folder be chosen, one on an
/// external disk for a start.
struct LocationRow: View {
    /// The folder that was chosen. `nil` is the folder for new machines.
    @Binding var location: URL?

    @Environment(ClientModel.self) private var client

    var body: some View {
        if let folder = location ?? client.host?.machinesDirectory {
            LabeledContent("Location") {
                HStack {
                    Text(folder.abbreviatedPath)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(folder.path)
                    Button("Choose…") {
                        if let chosen = FolderPanel.choose(message: "Choose the folder to keep the new virtual machine in.", startingAt: folder) {
                            location = chosen
                        }
                    }
                }
            }
        }
    }
}

/// The row that sets the size of the new machine's disk: any size, typed or stepped to.
struct DiskSizeRow: View {
    @Binding var gigabytes: Int
    /// The sizes a disk for this system can have.
    let range: ClosedRange<Int>

    /// What is in the field. A number that is being typed isn't one yet at every keystroke.
    @State private var text = ""

    var body: some View {
        LabeledContent("Disk Size") {
            HStack {
                TextField("Disk Size", text: $text)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 72)
                    .accessibilityLabel("Disk size in gigabytes")
                Text("GB")
                    .foregroundStyle(.secondary)
                Stepper("Disk Size", value: $gigabytes, in: range, step: 16)
                    .labelsHidden()
            }
        }
        .onAppear { text = String(gigabytes) }
        .onChange(of: text) {
            gigabytes = Int(text.trimmingCharacters(in: .whitespaces)) ?? 0
        }
        .onChange(of: gigabytes) {
            // Stepped to, or raised for a setup script.
            if Int(text.trimmingCharacters(in: .whitespaces)) ?? 0 != gigabytes {
                text = String(gigabytes)
            }
        }
    }

    /// What is wrong with a size, for the form to say and to hold the machine back for.
    static func problem(with gigabytes: Int, in range: ClosedRange<Int>) -> String? {
        range.contains(gigabytes) ? nil : "The disk can be from \(range.lowerBound) GB to \(range.upperBound) GB."
    }
}

/// The foot of a form: what is wrong with the name, or what else the window takes, and the buttons.
struct FormButtons: View {
    var problem: String?
    var canCreate: Bool
    /// Whether the form is in the window that files can be dropped on, and says so.
    var takesDroppedFiles = true
    let create: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack {
            if let problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if takesDroppedFiles {
                Text("Or drop an ISO, an IPSW or a virtual machine on this window.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Create", action: create)
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate)
        }
        .padding(16)
    }
}
