import SwiftUI
import SwiftVMProtocol

/// The sheet that adds setup scripts to the machine that is being created: the scripts the app
/// brings and those in the user's folder, a file, or one written on the spot. A list fetched
/// from elsewhere would be one more thing to pick from here.
struct SetupScriptChooser: View {
    let distribution: ControlResponse.Distribution
    /// The machine's scripts, in the order they run.
    @Binding var scripts: [SetupScriptChoice]

    @Environment(ClientModel.self) private var client
    @Environment(\.dismiss) private var dismiss
    /// Every script there is for the distribution. The user's folder is read when the sheet opens and
    /// when the app comes to the front, which is when a file may have been put there.
    @State private var catalog: [SetupScriptChoice] = []
    /// The files in the user's folder that can't be scripts, and why.
    @State private var skipped: [ControlResponse.ScriptCatalog.Skipped] = []
    @State private var problem: String?
    /// What was typed to narrow the list.
    @State private var filter = ""
    /// The script that is being written, while it is.
    @State private var isWriting = false
    @State private var draftName = ""
    @State private var draftSource = ""
    @State private var listing: ControlResponse.ScriptCatalog?
    @State private var isChangingScripts = false
    @State private var refresh = 0

    var body: some View {
        VStack(spacing: 0) {
            if isWriting {
                editor
            } else {
                list
            }
        }
        .frame(width: 540, height: 540)
        .disabled(isChangingScripts)
        .interactiveDismissDisabled(isChangingScripts)
        .task(id: refresh) { await loadCatalog() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh += 1
        }
    }

    // MARK: Picking

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Add Setup Scripts")
                        .font(.headline)
                    Text("For \(distribution.name). They run in the order you add them.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                FilterField(text: $filter)
            }
            .padding(16)

            Divider()
            if shownGroups.isEmpty, shownFiles.isEmpty, shownSkipped.isEmpty {
                ContentUnavailableView.search(text: filter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(shownGroups) { group in
                            card(group.title, rows: group.scripts, id: \.reference) { script in
                                SetupScriptRow(script: script.script, fromFile: script.file != nil, turn: turn(of: script)) { toggle(script) }
                            }
                        }
                        if !shownFiles.isEmpty {
                            card("From a File", rows: shownFiles, id: \.reference) { script in
                                SetupScriptRow(script: script.script, fromFile: script.file != nil, turn: turn(of: script)) { toggle(script) }
                            }
                        }
                        if !shownSkipped.isEmpty {
                            // A file that was meant to be here and isn't: better said than left to wonder about.
                            card("In Your Folder, but Not a Script", rows: shownSkipped, id: \.fileName) { file in
                                SkippedFileRow(file: file)
                            }
                        }
                    }
                    .padding(16)
                }
            }

            Divider()
            if let problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding([.horizontal, .top], 16)
            }
            HStack {
                Button("New Script…") {
                    problem = nil
                    isWriting = true
                }
                .disabled(listing == nil)
                Button("Choose File…") { chooseFile() }
                    .disabled(listing == nil)
                Button("Open Scripts Folder") { openFolder() }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        // The search field takes Escape first, to empty itself. With nothing in it the sheet goes,
        // and keeps what was added: there is nothing here to cancel.
        .onExitCommand { if !isChangingScripts { dismiss() } }
    }

    /// The rows under one heading, on a card of their own as the sections of the form are.
    private func card<Row>(
        _ title: String, rows: [Row], id: KeyPath<Row, some Hashable>, @ViewBuilder content: @escaping (Row) -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(rows, id: id) { row in
                    if row[keyPath: id] != rows.first?[keyPath: id] {
                        // From where the text starts, as the lines between the rows of a list are.
                        Divider()
                            .padding(.leading, SetupScriptRow.textInset)
                    }
                    content(row)
                }
            }
            .background(.fill.quaternary)
            .clipShape(.rect(cornerRadius: 10))
        }
    }

    /// What is listed of the catalog with the filter as it is.
    private var shownGroups: [SetupScriptChoice.Group] {
        SetupScriptChoice.groups(of: catalog, matching: filter)
    }

    private var shownFiles: [SetupScriptChoice] {
        files.filter { $0.matches(filter: filter) }
    }

    private var shownSkipped: [ControlResponse.ScriptCatalog.Skipped] {
        let typed = filter.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? skipped : skipped.filter { $0.fileName.localizedCaseInsensitiveContains(typed) }
    }

    /// The scripts that were added from a file, which the catalog doesn't list.
    private var files: [SetupScriptChoice] {
        scripts.filter { $0.file != nil }
    }

    /// When `script`'s turn is among those that are added, counting from 1, or `nil` if it isn't added.
    private func turn(of script: SetupScriptChoice) -> Int? {
        scripts.firstIndex { $0.reference == script.reference }.map { $0 + 1 }
    }

    /// Adds `script`, or takes it out if it is added.
    private func toggle(_ script: SetupScriptChoice) {
        problem = nil
        if turn(of: script) == nil {
            add(script)
        } else {
            scripts.removeAll { $0.reference == script.reference }
        }
    }

    /// Adds a script to the end of the machine's, unless the machine can take no more.
    private func add(_ script: SetupScriptChoice) {
        guard let listing else { return }
        guard scripts.count < listing.maximumPerMachine else {
            problem = "A machine is set up with \(listing.maximumPerMachine) scripts at most."
            return
        }
        scripts.append(script)
    }

    private func loadCatalog() async {
        do {
            let reply = try await client.connection.send(.init(command: .scriptCatalog))
            guard !Task.isCancelled else { return }
            guard let details = reply.scriptCatalog, let entries = reply.setupScripts else { throw ControlSocketError.invalidMessage }
            if listing == nil { draftSource = details.newScriptTemplate }
            listing = details
            catalog = entries.map { SetupScriptChoice(script: $0) }.filter { $0.supports(distribution) }
            skipped = details.skipped
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.message = "Choose a script to run in the new virtual machine the first time it starts."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isChangingScripts = true
        Task {
            defer { isChangingScripts = false }
            do {
                let selected = scripts.filter { $0.file == nil }.map(\.reference)
                let reply = try await client.connection.send(.init(
                    command: .readSetupScript, create: .init(distribution: distribution.id, scripts: selected), location: url.path
                ))
                guard let script = reply.setupScripts?.first, let source = reply.scriptSource else { throw ControlSocketError.invalidMessage }
                let choice = SetupScriptChoice(script: script, file: url, source: source)
                guard choice.supports(distribution) else {
                    problem = "\(script.name) isn't written for \(distribution.name). It is for: \(script.systems.joined(separator: ", "))."
                    return
                }
                guard !scripts.contains(where: { $0.source == source || $0.file == url }) else {
                    problem = "\(script.name) is added already."
                    return
                }
                problem = nil
                add(choice)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func openFolder() {
        Task {
            do {
                let reply = try await client.connection.send(.init(command: .makeScriptsDirectory))
                guard let path = reply.scriptsDirectory else { throw ControlSocketError.invalidMessage }
                NSWorkspace.shared.open(URL(filePath: path, directoryHint: .isDirectory))
                problem = nil
            } catch {
                problem = "The folder for your setup scripts couldn't be made: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Writing one

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Setup Script")
                .font(.headline)
            LabeledContent("Name") {
                TextField("Name", text: $draftName, prompt: Text("my-tools"))
                    .labelsHidden()
            }
            ScriptTextEditor(text: $draftSource)
                .clipShape(.rect(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            if let problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Runs as root. A line it prints that starts with “==> ” is the step SwiftVM shows. It is saved under this name in your scripts folder, where you can change it later.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    problem = nil
                    isWriting = false
                }
                .keyboardShortcut(.cancelAction)
                Button("Save and Add") { saveDraft() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draftName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
    }

    private func saveDraft() {
        isChangingScripts = true
        Task {
            defer { isChangingScripts = false }
            do {
                let reply = try await client.connection.send(.init(command: .saveSetupScript, name: draftName, scriptSource: draftSource))
                guard let script = reply.setupScripts?.first else { throw ControlSocketError.invalidMessage }
                refresh += 1
                isWriting = false
                draftName = ""
                draftSource = listing?.newScriptTemplate ?? ""
                let choice = SetupScriptChoice(script: script)
                // Saved either way. Only what is written for this system is run on it.
                if choice.supports(distribution) {
                    problem = nil
                    add(choice)
                } else {
                    problem = "\(script.name) is saved, but it isn't written for \(distribution.name), so it isn't added."
                }
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// One script in the list of those to add. The whole row is its checkbox: a click anywhere on it adds
/// the script or takes it out.
private struct SetupScriptRow: View {
    let script: SetupScriptSummary
    let fromFile: Bool
    /// When the script's turn is among those that are added, counting from 1, or `nil` if it isn't added.
    let turn: Int?
    let toggle: () -> Void

    static let markSize: CGFloat = 18
    static let spacing: CGFloat = 10
    static let padding: CGFloat = 12
    /// How far from the edge of a row its text starts.
    static let textInset = padding + markSize + spacing

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .top, spacing: Self.spacing) {
                mark
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(script.name)
                            .fontWeight(.medium)
                        if !fromFile && !script.isBuiltIn {
                            Text("From your folder")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(.fill.tertiary, in: .capsule)
                        }
                        Spacer(minLength: 12)
                        needs
                    }
                    // Under the name and what the script needs, so that it has the row's whole width.
                    if let summary = script.summary {
                        Text(summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .buttonStyle(SetupScriptRowStyle())
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(turn.map { "Added, number \($0)" } ?? "Not added")
    }

    /// The checkbox. Ticked, it says when the script's turn is: they run in the order they are added.
    private var mark: some View {
        ZStack {
            if let turn {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.accentColor)
                Text("\(turn)")
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            } else {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(.fill.secondary)
            }
        }
        .frame(width: Self.markSize, height: Self.markSize)
        .accessibilityHidden(true)
    }

    /// The least memory and disk the script asks for, kept short: it is the same two things on every row.
    @ViewBuilder
    private var needs: some View {
        let memory = script.minimumMemoryGigabytes
        let disk = script.minimumDiskGigabytes
        if memory != nil || disk != nil {
            let inWords = [memory.map { "\($0) GB of memory" }, disk.map { "a disk of \($0) GB" }]
                .compactMap { $0 }
                .joined(separator: " and ")
            HStack(spacing: 4) {
                need(memory, symbol: "memorychip")
                need(disk, symbol: "internaldrive")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .help("Needs at least \(inWords)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Needs at least \(inWords)")
        }
    }

    /// One of the two things a script can need. It keeps its place when the script doesn't say, so that
    /// memory is under memory and disk under disk all the way down the list.
    private func need(_ gigabytes: Int?, symbol: String) -> some View {
        HStack(spacing: 3) {
            if let gigabytes {
                Image(systemName: symbol)
                Text("\(gigabytes) GB")
                    .monospacedDigit()
            }
        }
        // Wider for the rare disk of three digits, and never on two lines.
        .fixedSize()
        .frame(minWidth: 52, alignment: .trailing)
    }
}

/// How a row of the list answers the pointer: lit up under it, as something that takes a click.
private struct SetupScriptRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Appearance(configuration: configuration)
    }

    /// A view of its own, because only a view can keep track of the pointer.
    private struct Appearance: View {
        let configuration: Configuration
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .padding(.horizontal, SetupScriptRow.padding)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(configuration.isPressed ? 0.1 : isHovering ? 0.05 : 0))
                // The room around the text takes the click too.
                .contentShape(.rect)
                .onHover { isHovering = $0 }
        }
    }
}

/// A file in the user's folder that can't be a script, with why. There is nothing to click.
private struct SkippedFileRow: View {
    let file: ControlResponse.ScriptCatalog.Skipped

    var body: some View {
        HStack(alignment: .top, spacing: SetupScriptRow.spacing) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .frame(width: SetupScriptRow.markSize, height: SetupScriptRow.markSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.fileName)
                    .fontWeight(.medium)
                Text(file.reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SetupScriptRow.padding)
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }
}

/// The field that narrows the list of scripts: the system's own search field, with the button that
/// empties it and Escape doing the same.
private struct FilterField: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Filter"
        field.delegate = context.coordinator
        field.setAccessibilityLabel("Filter scripts")
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        guard field.stringValue != text else { return }
        field.stringValue = text
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        private let text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            text.wrappedValue = field.stringValue
        }

        /// The button that empties the field doesn't count as typing, so it is heard of here.
        func searchFieldDidEndSearching(_ sender: NSSearchField) {
            text.wrappedValue = ""
        }
    }
}

/// A plain text editor for a script. What macOS does to prose would break a program: quotes that are
/// made to curl and two hyphens that are made a dash.
private struct ScriptTextEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.delegate = context.coordinator
        textView.string = text
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .regular)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.setAccessibilityLabel("Script")
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView, textView.string != text else { return }
        textView.string = text
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        private let text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
        }
    }
}
