import SwiftUI
import SwiftVMProtocol
import UniformTypeIdentifiers

struct LinuxMachineForm: View {
    enum Method: String, CaseIterable, Identifiable {
        case quickCreate = "Quick Create"
        case installer = "Installer Disc"

        var id: Self { self }
    }

    @Binding var source: NewMachineSource
    @Binding var mode: NewMachineMode
    let host: HostSnapshot
    let onReady: (UUID, Bool) -> Void

    @Environment(ClientModel.self) private var client
    @Environment(\.dismiss) private var dismiss

    @State private var method: Method
    @State private var distributions: [ControlResponse.Distribution] = []
    @State private var catalogProblem: String?
    @State private var distributionID = ""
    @State private var accountCheck = FormValidation()
    @State private var setupCheck = FormValidation()
    @State private var catalogRevision = 0
    /// What a Quick Create machine is set up with on its first start: the setup scripts that were
    /// added, in the order they run.
    @State private var scripts: [SetupScriptChoice] = []
    /// Which of them were taken out because they are no longer in the user's folder as scripts.
    @State private var missingScriptsNote: String?
    @State private var isAddingScripts = false
    @State private var installerURL: String?
    @State private var localISO: URL?

    /// - Parameter initialDisc: An installer disc image to start with, instead of Quick Create.
    init(source: Binding<NewMachineSource>, mode: Binding<NewMachineMode>, host: HostSnapshot,
         defaults: HostSnapshot.Recommendation, initialDisc: URL? = nil, onReady: @escaping (UUID, Bool) -> Void) {
        _source = source
        _mode = mode
        self.host = host
        self.onReady = onReady
        _cpuCount = State(initialValue: defaults.cpuCount)
        _memoryGigabytes = State(initialValue: Double(defaults.memorySize >> 30))
        _diskGigabytes = State(initialValue: Int(defaults.diskCapacity >> 30))
        _userName = State(initialValue: defaults.userName ?? NSUserName())
        _method = State(initialValue: initialDisc == nil ? .quickCreate : .installer)
        _installerURL = State(initialValue: initialDisc?.absoluteString)
        _localISO = State(initialValue: initialDisc)
    }

    @State private var name = MachineName()
    @State private var cpuCount: Int
    @State private var memoryGigabytes: Double
    @State private var diskGigabytes: Int
    @State private var userName: String
    @State private var password = ""
    @State private var installsSSHKey = true
    @State private var usesRosetta = false
    @State private var usesNestedVirtualization = false
    @State private var acceleratesGraphics = false
    @State private var compressesDisk = false
    @State private var startsWhenReady = true
    /// The folder to keep the machine in, if one was chosen.
    @State private var location: URL?

    /// Sizes used when setup scripts need a larger disk.
    private static let diskSizes = [16, 32, 64, 128, 256, 512, 1024]
    private var diskRange: ClosedRange<Int> { 8...host.maximumDiskGigabytes }
    private var maximumMemoryGigabytes: Double { Double(host.maximumGuestMemorySize >> 30) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                basicSections
                NewMachineAdvancedToggle(selection: $mode, summary: hardwareSummary)
                if mode == .advanced {
                    advancedSections
                }
            }
            .formStyle(.grouped)
            .scrollBounceBehavior(.basedOnSize)

            Divider()
            FormButtons(problem: catalogProblem ?? name.problem ?? diskProblem, canCreate: canCreate, create: create)
        }
        .frame(height: mode.formHeight)
        .sheet(isPresented: $isAddingScripts) {
            if let distribution = selectedDistribution {
                SetupScriptChooser(distribution: distribution, scripts: $scripts)
            }
        }
        .task {
            do {
                let reply = try await client.connection.send(.init(command: .distributions))
                guard let catalog = reply.distributions else { throw ControlSocketError.invalidMessage }
                distributions = catalog
                if distributionID.isEmpty { distributionID = quickCreate.first?.id ?? "" }
                if !isQuickCreate, installerURL == nil { installerURL = catalogInstallers.first?.installer.url }
                catalogProblem = nil
            } catch {
                catalogProblem = error.localizedDescription
            }
        }
        .task(id: account) {
            guard isQuickCreate else { return }
            let check = await FormValidation.check(.validateAccount, account, using: client.connection)
            if !Task.isCancelled { accountCheck = check }
        }
        .task(id: SetupCheck(form: setup, revision: catalogRevision)) {
            guard let setup else { return }
            let check = await FormValidation.check(.validateSetup, setup, using: client.connection)
            if !Task.isCancelled { setupCheck = check }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshScripts()
        }
        .onChange(of: distributionID) {
            // A script that isn't written for the system that is now chosen isn't offered for it.
            // One from a file stays, and is said not to fit.
            if let distribution = selectedDistribution {
                scripts.removeAll { $0.file == nil && !$0.supports(distribution) }
            }
            fitHardware()
        }
        .onChange(of: scripts) {
            fitHardware()
        }
    }

    // MARK: Essentials and advanced settings

    /// Collapsing Advanced never changes the installation method.
    private var isQuickCreate: Bool {
        method == .quickCreate
    }

    @ViewBuilder
    private var basicSections: some View {
        Section {
            NewMachineSourcePicker(selection: $source)
            Picker("Setup", selection: $method) {
                ForEach(Method.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu)
            if isQuickCreate {
                distributionPicker
                scriptRows
            } else {
                installerPicker
            }
            MachineNameField(name: $name, suggestion: suggestedName)
        } footer: {
            if !isQuickCreate {
                Text("Starts the installer from a disc image. Use this for other distributions.")
            } else if setup != nil, let problem = setupCheck.problem {
                Text(problem).foregroundStyle(.red)
            } else if let missingScriptsNote {
                Text(missingScriptsNote).foregroundStyle(.orange)
            } else {
                Text(setupNote ?? "Downloads a ready-made server. Add setup scripts for a desktop or other software.")
            }
        }

        if canAccelerateGraphics {
            Section {
                Toggle("Graphics acceleration", isOn: Binding(
                    get: { chosenAcceleratesGraphics }, set: { acceleratesGraphics = $0 }
                ))
            } footer: {
                Text(graphicsNote)
            }
        }

        if isQuickCreate {
            Section {
                SecureField("Password", text: $password, prompt: Text(isPasswordRequired ? "Required" : "Optional"))
            } header: {
                Text("Account")
            } footer: {
                if let problem = accountCheck.problem {
                    Text(problem).foregroundStyle(.red)
                } else {
                    Text("Sign in as “\(chosenUserName)” over SSH or on the console. Expand Advanced to change the account.")
                }
            }
        }
    }

    private var hardwareSummary: String {
        "\(chosenCPUCount) processors · \(chosenMemoryGigabytes) GB memory · \(chosenDiskGigabytes) GB disk"
    }

    // Collapsing Advanced only hides the controls. Creation still uses the entered settings.
    private var chosenCPUCount: Int { cpuCount }
    private var chosenMemoryGigabytes: Int { Int(memoryGigabytes) }
    private var chosenDiskGigabytes: Int { diskGigabytes }
    private var chosenUserName: String { userName.trimmingCharacters(in: .whitespaces) }
    private var chosenInstallsSSHKey: Bool { installsSSHKey }
    private var chosenLocation: URL? { location }
    private var chosenAcceleratesGraphics: Bool {
        acceleratesGraphics && canAccelerateGraphics
    }
    private var chosenUsesNestedVirtualization: Bool {
        usesNestedVirtualization && host.isNestedVirtualizationSupported && !chosenAcceleratesGraphics
    }

    /// Whether this copy of the app can give a Linux machine the Mac's GPU to draw with.
    private var canAccelerateGraphics: Bool {
        host.qemu.canAccelerateGraphics
    }

    private var graphicsNote: String {
        if chosenAcceleratesGraphics {
            "Draws with your Mac's GPU. The machine runs on QEMU: it can't be suspended or use Rosetta or nested virtualization, and shared folders added while it runs appear after a restart."
        } else if isQuickCreate, selectedScripts.contains(where: { $0.script.isDesktop == true }) {
            "Recommended for a desktop. Without it, the machine's processors draw everything on the screen."
        } else {
            "Draws with your Mac's GPU, for a smooth desktop."
        }
    }

    private var diskProblem: String? {
        DiskSizeRow.problem(with: diskGigabytes, in: diskRange)
    }

    @ViewBuilder
    private var advancedSections: some View {
        Section {
            Stepper(value: $cpuCount, in: 1...host.cpuCount) {
                LabeledContent("Processors", value: "\(cpuCount)")
            }
            LabeledContent("Memory") {
                HStack {
                    Slider(value: $memoryGigabytes, in: 1...maximumMemoryGigabytes, step: 1)
                        .accessibilityLabel("Memory")
                        .accessibilityValue("\(Int(memoryGigabytes)) GB")
                    Text("\(Int(memoryGigabytes)) GB")
                        .monospacedDigit()
                        .frame(width: 56, alignment: .trailing)
                }
            }
            DiskSizeRow(gigabytes: $diskGigabytes, range: diskRange)
            Toggle("Keep the disk compressed", isOn: $compressesDisk)
            // Apple silicon from the M3 on gives a guest the processor level that hypervisors run at. Only
            // Apple's virtualization passes it on: a machine with graphics acceleration runs on QEMU.
            if host.isNestedVirtualizationSupported, !chosenAcceleratesGraphics {
                Toggle("Run virtual machines inside it", isOn: $usesNestedVirtualization)
            }
            LocationRow(location: $location)
        } header: {
            Text("Hardware")
        } footer: {
            if let diskProblem {
                Text(diskProblem).foregroundStyle(.red)
            } else if chosenUsesNestedVirtualization {
                Text("Nested virtualization gives the guest KVM, for Docker Desktop, Firecracker, Android emulators and virtual machines of its own.")
            } else if compressesDisk {
                Text("A compressed disk usually takes less than half the space on your Mac. Writing to it is slower, and a crash of your Mac can cost what the guest wrote in its last second.")
            }
        }

        if method == .quickCreate {
            Section {
                TextField("User Name", text: $userName)
                Toggle("Sign in over SSH with my key", isOn: $installsSSHKey)
                // Rosetta is Apple's virtualization's, which a machine with graphics acceleration doesn't run on.
                if host.isLinuxRosettaInstalled, !chosenAcceleratesGraphics {
                    Toggle("Run x86-64 programs with Rosetta", isOn: $usesRosetta)
                }
            } header: {
                Text("Account Options")
            } footer: {
                if let problem = accountCheck.problem {
                    Text(problem).foregroundStyle(.red)
                } else if selectedScripts.contains(where: { $0.script.requiresPassword == true }) {
                    Text("A desktop asks for the password at its login screen. The account can use sudo without it.")
                } else {
                    Text("The password is used to sign in on the console. The account can use sudo without it.")
                }
            }
        }

        Section {
            Toggle("Start when ready", isOn: $startsWhenReady)
        }
    }

    // MARK: Distribution and setup scripts

    private var distributionPicker: some View {
        Picker("Distribution", selection: $distributionID) {
            ForEach(quickCreate) { distribution in
                Text(distribution.name).tag(distribution.id)
            }
        }
    }

    /// The scripts that were added, each on a row of its own, under the button that adds more.
    @ViewBuilder
    private var scriptRows: some View {
        LabeledContent("Setup Scripts") {
            HStack {
                if scripts.isEmpty {
                    Text("None")
                }
                Button("Add…") {
                    missingScriptsNote = nil
                    isAddingScripts = true
                }
            }
        }
        ForEach(Array(scripts.enumerated()), id: \.offset) { index, script in
            LabeledContent {
                Button {
                    scripts.remove(at: index)
                } label: {
                    Image(systemName: "minus.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Don't run “\(script.script.name)”")
                .accessibilityLabel("Remove \(script.script.name)")
            } label: {
                // With more than one, the number says when its turn is.
                Text(scripts.count > 1 ? "\(index + 1). \(script.script.name)" : script.script.name)
                Text(script.script.summary ?? (script.file != nil ? "From a file" : "A script of yours"))
            }
            .padding(.leading, 12)
        }
    }

    /// What the machine is set up with on its first start, in the order it runs.
    private var selectedScripts: [SetupScriptChoice] {
        isQuickCreate ? scripts : []
    }

    /// Reads what was added from the catalog again. A script in the user's folder may have been changed
    /// or taken away since, and the machine is made with what is there now.
    private func refreshScripts() {
        guard scripts.contains(where: { $0.file == nil }) else { return }
        Task {
            do {
                let reply = try await client.connection.send(.init(command: .scriptCatalog))
                guard let catalog = reply.setupScripts else { throw ControlSocketError.invalidMessage }
                replaceCatalogScripts(with: catalog)
                setupCheck = FormValidation()
                catalogRevision += 1
            } catch {
                client.generalError = .init(title: "Couldn't load setup scripts", message: error.localizedDescription)
            }
        }
    }

    private func replaceCatalogScripts(with catalog: [SetupScriptSummary]) {
        let refreshed = scripts.compactMap { script in
            script.file != nil ? script : catalog.first { $0.id == script.script.id }.map { SetupScriptChoice(script: $0) }
        }
        // What is gone is said to be gone: a machine without something that was picked is no surprise
        // to anyone who was told.
        let missing = scripts.filter { script in script.file == nil && !catalog.contains { $0.id == script.script.id } }
        if !missing.isEmpty {
            missingScriptsNote = "\(missing.map(\.script.name).joined(separator: ", ")) \(missing.count == 1 ? "is no longer a script in your folder, and was" : "are no longer scripts in your folder, and were") taken out. Add… lists the files that can't be read as scripts, and why."
        }
        if refreshed != scripts {
            scripts = refreshed
        }
    }

    /// A script can change on disk while its ID and all the form values stay the same.
    private struct SetupCheck: Equatable {
        let form: ControlRequest.CreateParameters?
        let revision: Int
    }

    private var setup: ControlRequest.CreateParameters? {
        guard isQuickCreate, !scripts.isEmpty, diskProblem == nil else { return nil }
        var form = ControlRequest.CreateParameters(
            distribution: distributionID, memoryGigabytes: chosenMemoryGigabytes, diskGigabytes: chosenDiskGigabytes
        )
        form.selectScripts(scripts)
        return form
    }

    /// What the chosen scripts mean for the machine's first start.
    private var setupNote: String? {
        let scripts = selectedScripts.map(\.script)
        guard let first = scripts.first else { return nil }
        var sentences: [String] = []
        if setupCheck.usesPreparedImage {
            sentences.append("Downloads a ready-made desktop. The first start sets up your account and guest tools, without building the applications.")
        } else if scripts.count == 1 {
            sentences.append(first.isDesktop == true
                ? "\(first.name) is installed the first time the machine starts, which takes about ten minutes and needs the internet."
                : "“\(first.name)” runs the first time the machine starts.")
        } else {
            sentences.append("The scripts run in this order the first time the machine starts.")
            if scripts.contains(where: { $0.isDesktop == true }) {
                sentences.append("A desktop takes about ten minutes and needs the internet.")
            }
        }
        if scripts.contains(where: { $0.restartsWhenDone == true }) {
            sentences.append(scripts.count == 1 ? "The machine restarts when it is done." : "The machine restarts when they are done.")
        }
        return sentences.joined(separator: " ")
    }

    /// Raises memory and disk to what the chosen scripts need. Nothing is lowered again: what was
    /// there before may have been chosen.
    private func fitHardware() {
        let scripts = selectedScripts.map(\.script)
        if let minimum = scripts.compactMap(\.minimumMemoryGigabytes).max() {
            memoryGigabytes = min(max(memoryGigabytes, Double(minimum)), maximumMemoryGigabytes)
        }
        if let minimum = scripts.compactMap(\.minimumDiskGigabytes).max(), diskGigabytes < minimum {
            diskGigabytes = Self.diskSizes.first { $0 >= minimum } ?? minimum
        }
    }

    // MARK: Installer source

    @ViewBuilder
    private var installerPicker: some View {
        Picker("Disc Image", selection: $installerURL) {
            if let localISO {
                Text(localISO.lastPathComponent).tag(String?.some(localISO.absoluteString))
            }
            ForEach(catalogInstallers, id: \.installer.url) { entry in
                Text("\(entry.distribution.name) \(entry.installer.name) (download)").tag(String?.some(entry.installer.url))
            }
            if localISO == nil, catalogInstallers.isEmpty {
                Text("None").tag(String?.none)
            }
        }
        LabeledContent("") {
            Button("Choose ISO File…") { chooseISO() }
        }
        .onAppear {
            if installerURL == nil {
                installerURL = catalogInstallers.first?.installer.url
            }
        }
    }

    private var catalogInstallers: [(distribution: ControlResponse.Distribution, installer: ControlResponse.Distribution.Installer)] {
        distributions.flatMap { distribution in
            distribution.installers.map { (distribution, $0) }
        }
    }

    private func chooseISO() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "iso") ?? .diskImage, .diskImage]
        panel.message = "Choose an ARM64 Linux installer image."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        localISO = url
        installerURL = url.absoluteString
    }

    // MARK: Validation

    private var selectedDistribution: ControlResponse.Distribution? {
        quickCreate.first { $0.id == distributionID }
    }

    private var quickCreate: [ControlResponse.Distribution] {
        distributions.filter(\.hasCloudImage)
    }

    /// Whether the account can't do without a password: a desktop asks for it at its login screen,
    /// and without the SSH key it is the only way in.
    private var isPasswordRequired: Bool {
        !chosenInstallsSSHKey || selectedScripts.contains(where: { $0.script.requiresPassword == true })
    }

    private var account: ControlRequest.CreateParameters {
        .init(distribution: isQuickCreate ? distributionID : "", user: chosenUserName, password: password,
              installsSSHKey: chosenInstallsSSHKey)
    }

    private var canCreate: Bool {
        guard name.isAvailable, diskProblem == nil else { return false }
        guard isQuickCreate else { return installerURL != nil }
        return selectedDistribution != nil && accountCheck.accepts(account) && (setup.map(setupCheck.accepts) ?? true)
            && !(isPasswordRequired && password.isEmpty)
    }

    private var suggestedName: String {
        var base = "Linux"
        if isQuickCreate {
            if let distribution = selectedDistribution {
                base = distribution.name.replacingOccurrences(of: " LTS", with: "")
                if let desktop = selectedScripts.first(where: { $0.script.isDesktop == true }) {
                    base += " \(desktop.script.name)"
                }
            }
        } else if let entry = catalogInstallers.first(where: { $0.installer.url == installerURL }) {
            base = entry.distribution.name.replacingOccurrences(of: " LTS", with: "")
        } else if let localISO, installerURL == localISO.absoluteString {
            base = localISO.deletingPathExtension().lastPathComponent
        }
        return base
    }

    private func create() {
        guard canCreate else { return }
        var form: ControlRequest.CreateParameters
        if isQuickCreate {
            form = account
            form.rosetta = usesRosetta && !chosenAcceleratesGraphics
            form.selectScripts(selectedScripts)
        } else if let entry = catalogInstallers.first(where: { $0.installer.url == installerURL }) {
            form = .init(distribution: entry.distribution.id, installerURL: entry.installer.url)
        } else {
            guard let localISO else { return }
            form = .init(distribution: "linux", installerPath: localISO.path)
        }
        form.name = name.trimmed
        form.cpuCount = chosenCPUCount
        form.memoryGigabytes = chosenMemoryGigabytes
        form.diskGigabytes = chosenDiskGigabytes
        form.nestedVirtualization = chosenUsesNestedVirtualization
        form.compressed = compressesDisk
        form.acceleratesGraphics = chosenAcceleratesGraphics
        form.location = chosenLocation?.path
        form.start = startsWhenReady
        client.create(form, onReady: onReady)
        dismiss()
    }
}
