import SwiftUI
import SwiftVMProtocol

/// A machine's own window: the guest display with a toolbar of live controls.
struct MachineWindow: View {
    let machineID: UUID?

    var body: some View {
        MachineLookup(machineID: machineID) { machine in
            MachineView(machine: machine)
        }
    }
}

struct MachineView: View {
    let machine: MachineSnapshot

    @Environment(AppModel.self) private var model
    @State private var isShowingSettings = false
    @State private var isShowingSnapshots = false
    /// Counts the times the window is to take the size that shows the guest's display pixel for pixel.
    @State private var sharpFits = 0
    /// A window resized by hand keeps its size when the display reattaches.
    @State private var appliedSharpFit = AppliedFit()

    private var message: VMErrorInfo? { model.client.machineErrors[machine.id] ?? machine.message }

    var body: some View {
        ZStack {
            Color.black
            if machine.hasDisplay, !model.isSeamless(machine),
               machine.state == .running || machine.state == .paused || machine.state == .stopping {
                display
            }
            if let activity = machine.activity {
                // A snapshot of a running guest suspends and resumes it; show one steady message instead
                // of every step in between.
                progressOverlay(activity.label + "…")
            } else {
                content
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .navigationTitle(machine.name)
        .toolbar {
            MachineToolbar(
                machine: machine, isShowingSettings: $isShowingSettings, isShowingSnapshots: $isShowingSnapshots,
                onReturnToSharpSize: { sharpFits += 1 }
            )
        }
        .windowToolbarFullScreenVisibility(.onHover)
        .focusedSceneValue(\.machineID, machine.id)
        .focusedSceneValue(\.machineActions, MachineActions(
            showSettings: { isShowingSettings = true },
            showSnapshots: { isShowingSnapshots = true }
        ))
        .sheet(isPresented: $isShowingSettings) {
            MachineSettingsView(machine: machine)
        }
        .sheet(isPresented: $isShowingSnapshots) {
            SnapshotsView(machine: machine)
        }
        .alert(
            message?.title ?? "",
            isPresented: Binding(get: { message != nil }, set: { [message] shown in
                if !shown, let message { model.client.dismiss(message, for: machine.id) }
            }),
            presenting: message
        ) { error in
            MessageButtons(message: error)
        } message: { error in
            Text(error.message)
        }
        // A guest that keeps the size it started at is shown sharp: the window takes that size as it
        // opens, and again once the guest has started at another.
        .onChange(of: machine.displaySize, initial: true) {
            if machine.startsAtDisplaySize, machine.hasStartingDisplaySize {
                sharpFits += 1
            }
        }
        .onAppear { model.openMachineWindows.insert(machine.id) }
        .onDisappear { model.openMachineWindows.remove(machine.id) }
    }

    @ViewBuilder
    private var content: some View {
        switch machine.state {
        case .stopped:
            placeholder(
                title: machine.name,
                detail: Formatting.summary(of: machine),
                actionTitle: "Start",
                action: { model.client.perform(.start, on: machine) }
            )
        case .suspended:
            placeholder(
                title: "\(machine.name) is suspended",
                detail: "Its state is saved on disk and uses no memory.",
                actionTitle: "Resume",
                action: { model.client.perform(.start, on: machine) }
            )
        case .starting, .restoring, .suspending:
            progressOverlay(machine.state.label + "…")
        case .running where model.isSeamless(machine):
            // Its windows are on the Mac one by one. The whole screen here would ask for a size of
            // its own, and take the guest's windows away from where they are.
            placeholder(
                title: "\(machine.name) is in Seamless Mode",
                detail: "Its windows are on your desktop. Click SwiftVM in the Dock for the Start menu.",
                actionTitle: "Exit Seamless Mode",
                actionImage: "macwindow",
                action: { model.exitSeamlessMode(machine.id, reopeningWindow: false) }
            )
        case .running, .stopping:
            if machine.fileTransfer != nil || machine.guestToolsProgress != nil || machine.setupTitle != nil {
                VStack(spacing: 8) {
                    if let transfer = machine.fileTransfer {
                        progressBanner(
                            title: Formatting.transferTitle(transfer),
                            detail: Formatting.transferDetail(transfer),
                            fraction: transfer.fraction
                        )
                    }
                    if let tools = machine.guestToolsProgress {
                        progressBanner(
                            title: "Installing Guest Tools",
                            detail: Formatting.guestToolsDetail(tools),
                            fraction: tools.fraction
                        )
                    }
                    if let title = machine.setupTitle {
                        progressBanner(
                            title: title,
                            detail: machine.setupActivity == title ? nil : machine.setupActivity,
                            fraction: nil
                        )
                    }
                }
                .padding(.bottom, 20)
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
        case .paused:
            Color.black.opacity(0.45)
            VStack(spacing: 14) {
                Text("Paused")
                    .font(.title2.weight(.semibold))
                Button("Resume") { model.client.perform(.resume, on: machine) }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
            }
            .foregroundStyle(.white)
        }
    }

    private var display: some View {
        MachineDisplayContainer(
            machine: machine,
            // Not the firmware's sizes the display shows on its way to its own.
            sharpFit: machine.startsAtDisplaySize && machine.hasStartingDisplaySize
                ? machine.displaySize.map { DisplayFit(size: $0, request: sharpFits) } : nil,
            appliedFit: appliedSharpFit
        ) { [client = model.client, id = machine.id, name = machine.name] problem in
            guard let problem else { return }
            client.report(.init(title: "Couldn't show the display of “\(name)”", message: problem), for: id)
        }
        .accessibilityLabel("Display of \(machine.name)")
    }

    private func progressOverlay(_ title: String) -> some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
            Text(title)
                .font(.headline)
        }
        .padding(28)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .transition(.opacity)
        // One announcement, "Starting…", rather than a nameless progress indicator and a text.
        .accessibilityElement(children: .combine)
    }

    /// Background work in or for the guest, shown at the foot of the display so what is on the screen
    /// stays visible and interactive.
    @ViewBuilder
    private func progressBanner(title: String, detail: String?, fraction: Double?) -> some View {
        if let fraction {
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title + "…")
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let detail {
                        Text(detail)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }
            .frame(width: 260, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
            .transition(.opacity)
            // What is under it belongs to the guest.
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
        } else {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title + "…")
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let detail {
                        Text(detail)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .transition(.opacity)
            // What is under it belongs to the guest.
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
        }
    }

    private func placeholder(
        title: String, detail: String, actionTitle: String, actionImage: String = "play.fill", action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 18) {
            OSGlyph(os: machine.configuration.os, size: 74)
            VStack(spacing: 6) {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
            }
            Button(action: action) {
                Label(actionTitle, systemImage: actionImage)
                    .padding(.horizontal, 10)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .padding(40)
    }
}

/// A size of the guest's display for the window to show pixel for pixel, asked for anew whenever
/// `request` changes.
struct DisplayFit: Equatable {
    var size: DisplayPixels
    var request: Int
}

/// The last ``DisplayFit`` a machine's window took.
final class AppliedFit {
    var request: Int?
}

/// SwiftUI updates the same attachment as state changes arrive from the daemon.
struct MachineDisplayContainer: NSViewRepresentable {
    let machine: MachineSnapshot
    let sharpFit: DisplayFit?
    let appliedFit: AppliedFit
    let onEnd: (String?) -> Void

    func makeNSView(context: Context) -> DisplayContainerView {
        DisplayContainerView(display: MachineDisplayView(machine: machine, onEnd: onEnd), appliedFit: appliedFit)
    }

    func updateNSView(_ container: DisplayContainerView, context: Context) {
        container.display.configure(machine.configuration)
        container.fit(sharpFit)
    }
}

final class DisplayContainerView: NSView {
    let display: MachineDisplayView
    private let appliedFit: AppliedFit
    private var pendingFit: DisplayFit?

    /// Gives the window the size that shows the display at `fit` pixel for pixel, once per request.
    func fit(_ fit: DisplayFit?) {
        guard let fit, fit.request != appliedFit.request else { return }
        pendingFit = fit
        applyPendingFit()
    }

    private func applyPendingFit() {
        guard let fit = pendingFit, let window, let visible = window.screen?.visibleFrame,
              !window.styleMask.contains(.fullScreen)
        else { return }
        pendingFit = nil
        appliedFit.request = fit.request
        let scale = window.backingScaleFactor
        // What the window has besides the display, which takes the room below its title bar and toolbar.
        // The display's own view may not have been laid out to that yet.
        let extraWidth = window.frame.width - window.contentLayoutRect.width
        let extraHeight = window.frame.height - window.contentLayoutRect.height
        let size = CGSize(width: CGFloat(fit.size.width) / scale + extraWidth, height: CGFloat(fit.size.height) / scale + extraHeight)
        // A display larger than the screen stays scaled; the title bar says how to make it sharp.
        guard size.width <= visible.width, size.height <= visible.height else { return }
        var frame = window.frame
        // Grown or shrunk from its top left corner, and kept on the screen.
        frame.origin.y += frame.height - size.height
        frame.size = size
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - size.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - size.height)
        window.setFrame(frame, display: true, animate: true)
    }

    init(display: MachineDisplayView, appliedFit: AppliedFit) {
        self.display = display
        self.appliedFit = appliedFit
        super.init(frame: .zero)
        display.autoresizingMask = [.width, .height]
        addSubview(display)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(display)
        // Laid out first, so that what the window has besides the display is known.
        DispatchQueue.main.async { [weak self] in self?.applyPendingFit() }
    }
}

/// What the focused window can show for its machine, for menu commands.
struct MachineActions {
    var showSettings: () -> Void
    var showSnapshots: () -> Void
}

extension FocusedValues {
    /// The machine shown in the focused window, for menu commands.
    @Entry var machineID: UUID?
    @Entry var machineActions: MachineActions?
}
