import SwiftUI
import SwiftVMProtocol
import UniformTypeIdentifiers

struct MacMachineForm: View {
    /// What is known about the newest macOS this Mac can run.
    enum LatestImage {
        case loading
        case available(ControlResponse.RestoreImage)
        case unavailable(String)
    }

    @Binding var source: NewMachineSource
    @Binding var mode: NewMachineMode
    let host: HostSnapshot
    /// A restore image to start with, instead of the latest macOS.
    var initialImage: URL?
    let onReady: (UUID, Bool) -> Void

    @Environment(ClientModel.self) private var client
    @Environment(\.dismiss) private var dismiss

    @State private var latest = LatestImage.loading
    @State var settings: MacMachineSettings
    @State private var accountCheck = FormValidation()
    @State private var localFile: URL?
    @State private var checkingFile: URL?
    @State private var lookupAttempt = 0
    @State private var localImage: ControlResponse.RestoreImage?
    @State private var localImageProblem: String?
    @State private var usesLocalImage = false
    @State private var name = MachineName()

    /// macOS and what it installs with it don't fit on less.
    private var diskRange: ClosedRange<Int> { 64...host.maximumDiskGigabytes }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                sourceSection
                accountSection
                NewMachineAdvancedToggle(selection: $mode, summary: hardwareSummary)
                if mode == .advanced {
                    hardwareSection
                    accountOptionsSection
                }
            }
            .formStyle(.grouped)
            .scrollBounceBehavior(.basedOnSize)

            Divider()
            FormButtons(problem: name.problem ?? diskProblem, canCreate: canCreate, create: create)
        }
        .frame(height: mode.formHeight)
        .task(id: lookupAttempt) { await lookUpLatest() }
        .task {
            if let initialImage {
                await useLocalImage(at: initialImage)
            }
        }
        .task(id: settings.account) {
            let check = await FormValidation.check(.validateAccount, settings.account, using: client.connection)
            if !Task.isCancelled { accountCheck = check }
        }
        .onChange(of: selectedImage) {
            // A newer system can ask for more than the defaults.
            settings.cpuCount = max(settings.cpuCount, minimumCPUCount)
            settings.memoryGigabytes = min(max(settings.memoryGigabytes, minimumMemoryGigabytes), maximumMemoryGigabytes)
        }
    }

    private var sourceSection: some View {
        Section {
            NewMachineSourcePicker(selection: $source)
            Picker("Version", selection: versionBinding) {
                Text(latestTitle).tag(false)
                if let localImage, let localFile {
                    Text("\(localImage.os.productName ?? "macOS") (\(localFile.lastPathComponent))").tag(true)
                }
            }
            LabeledContent("") {
                HStack {
                    if case .unavailable = latest {
                        Button("Try Again") { lookupAttempt += 1 }
                    }
                    Button("Choose Restore Image…") { chooseImage() }
                }
            }
            MachineNameField(name: $name, suggestion: selectedImage.map { "macOS \($0.majorVersion)" } ?? "macOS")
        } footer: {
            if let problem = sourceProblem {
                Text(problem).foregroundStyle(.red)
            } else {
                Text(sourceNote)
            }
        }
    }

    private var hardwareSection: some View {
        Section {
            Stepper(value: $settings.cpuCount, in: minimumCPUCount...max(host.cpuCount, minimumCPUCount)) {
                LabeledContent("Processors", value: "\(settings.cpuCount)")
            }
            LabeledContent("Memory") {
                HStack {
                    // A slider needs room to move; on a small Mac the minimum is all there is.
                    if maximumMemoryGigabytes > minimumMemoryGigabytes {
                        Slider(value: $settings.memoryGigabytes, in: minimumMemoryGigabytes...maximumMemoryGigabytes, step: 1)
                            .accessibilityLabel("Memory")
                            .accessibilityValue("\(Int(settings.memoryGigabytes)) GB")
                    }
                    Text("\(Int(settings.memoryGigabytes)) GB")
                        .monospacedDigit()
                        .frame(width: 56, alignment: .trailing)
                }
            }
            DiskSizeRow(gigabytes: $settings.diskGigabytes, range: diskRange)
            LocationRow(location: $settings.location)
        } header: {
            Text("Hardware")
        } footer: {
            if let diskProblem {
                Text(diskProblem).foregroundStyle(.red)
            }
        }
    }

    private var accountSection: some View {
        Section {
            if setsUpAccount {
                SecureField("Password", text: $settings.password, prompt: Text("Required"))
            } else {
                Text("Versions before macOS \(selectedImage?.minimumProvisioningVersion ?? 27) can't be set up automatically. Create the account in the setup assistant when the virtual machine first starts.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Account")
        } footer: {
            if setsUpAccount {
                if let problem = accountCheck.problem {
                    Text(problem).foregroundStyle(.red)
                } else {
                    Text("macOS creates the account “\(settings.account.user ?? "")” on first start. The virtual machine starts when installation finishes. Expand Advanced to change the account.")
                }
            }
        }
    }

    @ViewBuilder
    private var accountOptionsSection: some View {
        if setsUpAccount {
            Section("Account Options") {
                TextField("Full Name", text: $settings.fullName)
                TextField("Account Name", text: $settings.userName)
                Toggle("Log in automatically", isOn: $settings.logsInAutomatically)
                Toggle("Sign in over SSH with my key", isOn: $settings.installsSSHKey)
            }
        }
    }

    private var hardwareSummary: String {
        "\(settings.cpuCount) processors · \(Int(settings.memoryGigabytes)) GB memory · \(settings.diskGigabytes) GB disk"
    }

    // MARK: Restore image

    private var selectedImage: ControlResponse.RestoreImage? {
        if usesLocalImage {
            return localImage
        }
        if case .available(let image) = latest {
            return image
        }
        return nil
    }

    /// Switching versions by hand puts an earlier complaint about a file out of date.
    private var versionBinding: Binding<Bool> {
        Binding(get: { usesLocalImage }, set: { newValue in
            usesLocalImage = newValue
            localImageProblem = nil
        })
    }

    private var latestTitle: String {
        switch latest {
        case .loading: "Latest macOS"
        case .available(let image): "Latest (\(image.os.productName ?? "macOS"))"
        case .unavailable: "Latest macOS (unavailable)"
        }
    }

    /// Why the chosen version can't be installed, if it can't.
    private var sourceProblem: String? {
        // A file that was just turned down is what the user is looking at, whatever is still selected.
        if let localImageProblem {
            return localImageProblem
        }
        if usesLocalImage {
            if let localImage, localImage.minimumCPUCount == nil {
                return "This Mac can't run \(localImage.os.productName ?? "macOS") in a virtual machine."
            }
            return nil
        }
        if case .unavailable(let reason) = latest {
            return "Couldn't look up the latest macOS: \(reason) You can still install from a restore image file."
        }
        return nil
    }

    private var sourceNote: String {
        guard let image = selectedImage else { return "Checking for the latest macOS…" }
        if usesLocalImage {
            return "Installs \(image.os.summary) from the chosen file. This takes several minutes."
        }
        if image.isCached {
            return "\(image.os.summary) is already downloaded. Installing it takes several minutes."
        }
        if let latestDownloadSize = image.downloadSize, latestDownloadSize >= 0 {
            return "Downloads \(image.os.summary) from Apple (\(Formatting.bytes(UInt64(latestDownloadSize)))) and installs it. This takes a while; you can keep using your Mac."
        }
        return "Downloads \(image.os.summary) from Apple and installs it. This takes a while; you can keep using your Mac."
    }

    private func lookUpLatest() async {
        latest = .loading
        do {
            let reply = try await client.connection.send(.init(command: .restoreImage))
            guard let image = reply.restoreImage else { throw ControlSocketError.invalidMessage }
            if !Task.isCancelled { latest = .available(image) }
        } catch {
            guard !Task.isCancelled else { return }
            latest = .unavailable(error.localizedDescription)
        }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ipsw") ?? .data]
        panel.message = "Choose a macOS restore image (IPSW) for Apple silicon."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await useLocalImage(at: url) }
    }

    private func useLocalImage(at url: URL) async {
        checkingFile = url
        defer { if checkingFile == url { checkingFile = nil } }
        do {
            let reply = try await client.connection.send(.init(command: .restoreImage, location: url.path))
            guard checkingFile == url else { return }
            guard let image = reply.restoreImage else { throw ControlSocketError.invalidMessage }
            localImage = image
            localFile = url
            localImageProblem = nil
            usesLocalImage = true
        } catch {
            guard checkingFile == url else { return }
            localImageProblem = "“\(url.lastPathComponent)” isn't a usable restore image: \(error.localizedDescription)"
        }
    }

    // MARK: Limits

    private var minimumCPUCount: Int {
        selectedImage?.minimumCPUCount ?? 2
    }

    private var minimumMemoryGigabytes: Double {
        Double(selectedImage?.minimumMemoryGigabytes ?? 4)
    }

    private var maximumMemoryGigabytes: Double {
        max(Double(host.maximumGuestMemorySize >> 30), minimumMemoryGigabytes)
    }

    // MARK: Validation

    private var setsUpAccount: Bool {
        selectedImage?.supportsProvisioning ?? true
    }

    private var diskProblem: String? {
        DiskSizeRow.problem(with: settings.diskGigabytes, in: diskRange)
    }

    private var canCreate: Bool {
        guard name.isAvailable, diskProblem == nil, checkingFile == nil,
              selectedImage?.minimumCPUCount != nil, selectedImage?.minimumMemorySize != nil else { return false }
        return !setsUpAccount || (!settings.password.isEmpty && accountCheck.accepts(settings.account))
    }

    private func create() {
        guard canCreate, let selectedImage else { return }
        let form = settings.request(name: name.trimmed, image: selectedImage, file: usesLocalImage ? localFile : nil)
        client.create(form, onReady: onReady)
        dismiss()
    }
}
