import SwiftUI
import UniformTypeIdentifiers
import SwiftVMProtocol

/// Editable Windows settings, independent of which controls are expanded.
struct WindowsMachineSettings {
    var cpuCount: Int
    var memoryGigabytes: Double
    var diskGigabytes: Int
    var fullName: String
    var userName: String
    var password = ""
    var installsSSHKey = true
    var compressesDisk = false
    var acceleratesGraphics = false
    var location: URL?

    init(defaults: HostSnapshot.Recommendation) {
        cpuCount = defaults.cpuCount
        memoryGigabytes = Double(defaults.memorySize >> 30)
        diskGigabytes = Int(defaults.diskCapacity >> 30)
        userName = defaults.userName ?? NSUserName()
        fullName = NSFullUserName()
    }

    var account: ControlRequest.CreateParameters {
        .init(distribution: ControlRequest.CreateParameters.windows, user: userName.trimmingCharacters(in: .whitespaces),
              password: password.isEmpty ? nil : password, installsSSHKey: installsSSHKey, fullName: fullName)
    }

    func request(name: String, disc: URL?, start: Bool) -> ControlRequest.CreateParameters {
        var form = account
        form.name = name
        form.installerPath = disc?.path
        form.cpuCount = cpuCount
        form.memoryGigabytes = Int(memoryGigabytes)
        form.diskGigabytes = diskGigabytes
        form.windowsDisplay = SharpDisplay.startingSize()
        form.compressed = compressesDisk
        form.acceleratesGraphics = acceleratesGraphics
        form.location = location?.path
        form.start = start
        return form
    }
}

/// The form for a Windows machine: Windows 11 from Microsoft or a disc of the user's, installed without
/// anyone sitting through its setup.
struct WindowsMachineForm: View {
    @Binding var source: NewMachineSource
    @Binding var mode: NewMachineMode
    let host: HostSnapshot
    /// An installer disc to start with, instead of Microsoft's download.
    var initialDisc: URL?
    let onReady: (UUID, Bool) -> Void

    @Environment(ClientModel.self) private var client
    @Environment(\.dismiss) private var dismiss

    @State private var localDisc: URL?
    @State private var localDiscProblem: String?
    @State private var usesLocalDisc = false
    @State private var name = MachineName()
    @State var settings: WindowsMachineSettings
    @State private var accountCheck = FormValidation()
    @State private var checkingDisc: URL?
    @State private var startsWhenReady = true

    /// Windows 11 doesn't install on less, and wants room for its updates.
    private var diskRange: ClosedRange<Int> { 64...host.maximumDiskGigabytes }
    private static let minimumMemoryGigabytes = 4.0

    var body: some View {
        VStack(spacing: 0) {
            Form {
                sourceSection
                accountSection
                if canAccelerateGraphics {
                    graphicsSection
                }
                NewMachineAdvancedToggle(selection: $mode, summary: hardwareSummary)
                if mode == .advanced {
                    hardwareSection
                    optionsSection
                }
            }
            .formStyle(.grouped)
            .scrollBounceBehavior(.basedOnSize)

            Divider()
            FormButtons(problem: name.problem ?? diskProblem, canCreate: canCreate, create: create)
        }
        .frame(height: mode.formHeight)
        .onAppear {
            if let initialDisc {
                useLocalDisc(at: initialDisc)
            }
        }
        .task(id: settings.account) {
            let check = await FormValidation.check(.validateAccount, settings.account, using: client.connection)
            if !Task.isCancelled { accountCheck = check }
        }
    }

    private var sourceSection: some View {
        Section {
            NewMachineSourcePicker(selection: $source)
            Picker("Version", selection: $usesLocalDisc) {
                Text("Windows 11 for Arm, from Microsoft").tag(false)
                if let localDisc {
                    Text(localDisc.lastPathComponent).tag(true)
                }
            }
            // A disc that was turned down is of no concern once another version is chosen.
            .onChange(of: usesLocalDisc) { localDiscProblem = nil }
            LabeledContent("") {
                Button("Choose ISO…") { chooseDisc() }
            }
            MachineNameField(name: $name, suggestion: "Windows 11")
        } footer: {
            if !isEngineAvailable {
                Text("This copy of SwiftVM was built without QEMU, which runs Windows.").foregroundStyle(.red)
            } else if let localDiscProblem {
                Text(localDiscProblem).foregroundStyle(.red)
            } else {
                Text(sourceNote)
            }
        }
    }

    private var accountSection: some View {
        Section {
            SecureField("Password", text: $settings.password, prompt: Text("Required"))
        } header: {
            Text("Account")
        } footer: {
            if let problem = accountCheck.problem {
                Text(problem).foregroundStyle(.red)
            } else {
                Text("Windows creates the account “\(settings.userName)” and logs in to it by itself. Expand Advanced to change the account.")
            }
        }
    }

    /// Whether this copy of the app can give a Windows machine the Mac's GPU to draw with.
    private var canAccelerateGraphics: Bool {
        host.qemu.canAccelerateWindowsGraphics
    }

    private var graphicsSection: some View {
        Section {
            Toggle("Graphics acceleration (experimental)", isOn: $settings.acceleratesGraphics)
        } footer: {
            Text(settings.acceleratesGraphics
                ? "Draws with your Mac's GPU, for smooth 3D and video. With current guest tools and the bundled driver, Windows follows the window as you resize it. Older drivers need a restart to make it sharp at a new size."
                : "Windows is sharp at any window size, and follows the window as you resize it. Graphics are drawn by the processors, so 3D apps and video are slower.")
        }
    }

    private var hardwareSection: some View {
        Section {
            Stepper(value: $settings.cpuCount, in: 2...max(host.cpuCount, 2)) {
                LabeledContent("Processors", value: "\(settings.cpuCount)")
            }
            LabeledContent("Memory") {
                HStack {
                    if maximumMemoryGigabytes > Self.minimumMemoryGigabytes {
                        Slider(value: $settings.memoryGigabytes, in: Self.minimumMemoryGigabytes...maximumMemoryGigabytes, step: 1)
                            .accessibilityLabel("Memory")
                            .accessibilityValue("\(Int(settings.memoryGigabytes)) GB")
                    }
                    Text("\(Int(settings.memoryGigabytes)) GB")
                        .monospacedDigit()
                        .frame(width: 56, alignment: .trailing)
                }
            }
            DiskSizeRow(gigabytes: $settings.diskGigabytes, range: diskRange)
            Toggle("Keep the disk compressed", isOn: $settings.compressesDisk)
            LocationRow(location: $settings.location)
        } header: {
            Text("Hardware")
        } footer: {
            if let diskProblem {
                Text(diskProblem).foregroundStyle(.red)
            }
        }
    }

    private var optionsSection: some View {
        Section("Account Options") {
            TextField("Full Name", text: $settings.fullName)
            TextField("Account Name", text: $settings.userName)
            Toggle("Sign in over SSH with my key", isOn: $settings.installsSSHKey)
            Toggle("Start when ready", isOn: $startsWhenReady)
        }
    }

    private var hardwareSummary: String {
        "\(settings.cpuCount) processors · \(Int(settings.memoryGigabytes)) GB memory · \(settings.diskGigabytes) GB disk"
    }

    private var sourceNote: String {
        if usesLocalDisc, let localDisc {
            return "Installs Windows from “\(localDisc.lastPathComponent)”, with the drivers for virtual machines, and sets it up by itself. This takes about half an hour."
        }
        return "Downloads Windows 11 from Microsoft (about 9 GB) and the drivers for virtual machines, installs Windows and sets it up by itself. This takes a while; you can keep using your Mac."
    }

    // MARK: The installer

    private func chooseDisc() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "iso") ?? .diskImage]
        panel.message = "Choose a Windows 11 installer disc image (ISO) for Arm."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        useLocalDisc(at: url)
    }

    private func useLocalDisc(at url: URL) {
        checkingDisc = url
        Task {
            defer { if checkingDisc == url { checkingDisc = nil } }
            do {
                _ = try await client.connection.send(.init(command: .inspectWindowsISO, location: url.path))
                guard checkingDisc == url else { return }
                localDisc = url
                localDiscProblem = nil
                usesLocalDisc = true
            } catch {
                if checkingDisc == url { localDiscProblem = error.localizedDescription }
            }
        }
    }

    // MARK: Validation

    private var isEngineAvailable: Bool {
        host.qemu.isAvailable
    }

    private var maximumMemoryGigabytes: Double {
        max(Double(host.maximumGuestMemorySize >> 30), Self.minimumMemoryGigabytes)
    }

    private var diskProblem: String? {
        DiskSizeRow.problem(with: settings.diskGigabytes, in: diskRange)
    }

    private var canCreate: Bool {
        isEngineAvailable && name.isAvailable && diskProblem == nil && accountCheck.accepts(settings.account)
            && !settings.password.isEmpty && checkingDisc == nil && (!usesLocalDisc || localDisc != nil)
    }

    private func create() {
        guard canCreate else { return }
        let form = settings.request(name: name.trimmed, disc: usesLocalDisc ? localDisc : nil, start: startsWhenReady)
        client.create(form, onReady: onReady)
        dismiss()
    }
}
