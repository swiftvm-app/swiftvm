import AppKit
import Foundation
import SwiftUI
import SwiftVMProtocol
import Testing
@testable import SwiftVM

@MainActor
@Suite struct MachineListingTests {
    @Test func deleteAllSkipsActiveAndBusyMachines() {
        let client = ClientModel()
        client.apply(.machine(machineSnapshot("Running", state: .running)))
        client.apply(.machine(machineSnapshot("Busy", activity: .duplicating)))
        client.apply(.machine(machineSnapshot("Stopped")))
        client.apply(.machine(machineSnapshot("Suspended", state: .suspended)))
        #expect(client.removableMachines.map(\.name) == ["Stopped", "Suspended"])
    }

    @Test func machinesThatHoldAGuestAreListedFirst() {
        let stopped = machineSnapshot("Stopped")
        let running = machineSnapshot("Running", state: .running)
        let suspended = machineSnapshot("Suspended", state: .suspended)
        let paused = machineSnapshot("Paused", state: .paused)

        let groups = MachineListing.groups(of: [stopped, running, suspended, paused], sortedBy: .created)

        // Within a group, in the order the library has them.
        #expect(groups.running.map(\.name) == ["Running", "Paused"])
        #expect(groups.notRunning.map(\.name) == ["Stopped", "Suspended"])
        #expect(groups.all.map(\.name) == ["Running", "Paused", "Stopped", "Suspended"])
        #expect(!groups.isEmpty)
    }

    @Test func sortsByNameTheWayTheFinderDoes() {
        let machines = ["VM 10", "vm 2", "Alpha"].map { machineSnapshot($0) }

        #expect(MachineListing.groups(of: machines, sortedBy: .name).notRunning.map(\.name) == ["Alpha", "vm 2", "VM 10"])
        #expect(MachineListing.groups(of: machines, sortedBy: .created).notRunning.map(\.name) == ["VM 10", "vm 2", "Alpha"])
    }

    @Test func theFilterLeavesOutOtherSystems() {
        let linux = machineSnapshot("Linux")
        let mac = machineSnapshot("Mac", os: GuestOS(family: .macOS))

        #expect(MachineListing.groups(of: [linux, mac], sortedBy: .created, showing: .macOS).all.map(\.name) == ["Mac"])
        #expect(MachineListing.groups(of: [linux, mac], sortedBy: .created, showing: nil).all.map(\.name) == ["Linux", "Mac"])
        #expect(MachineListing.groups(of: [linux, mac], sortedBy: .created, showing: .windows).isEmpty)
    }

    @Test func aMachineThatIsOffSaysWhatItIsMadeOf() {
        let memory = Formatting.bytes(4 << 30)
        let stopped = machineSnapshot("Box")
        let suspended = machineSnapshot("Asleep", state: .suspended)

        // The address a stopped machine has reserved is no news.
        #expect(MachineListing.statusLine(for: stopped, address: "192.168.64.3", sshCommand: "ssh box") == "2 CPU · \(memory) RAM · Ubuntu 26.04 LTS")
        #expect(MachineListing.statusLine(for: suspended) == "Suspended · 2 CPU · \(memory) RAM")
    }

    @Test func aRunningMachineSaysWhereItIsReached() {
        let machine = machineSnapshot("Box", state: .running)

        #expect(MachineListing.statusLine(for: machine, address: "192.168.64.3", sshCommand: "ssh box") == "192.168.64.3 · ssh box")
        #expect(MachineListing.statusLine(for: machine, address: "192.168.64.3") == "192.168.64.3")
        // Nothing is known yet in the first moments of a start.
        #expect(MachineListing.statusLine(for: machine) == "Running")

        let paused = machineSnapshot("Box", state: .paused)
        #expect(MachineListing.statusLine(for: paused, address: "192.168.64.3", sshCommand: "ssh box") == "Paused · 192.168.64.3")
    }

    @Test func workOnAMachinesFilesComesBeforeItsState() {
        let machine = machineSnapshot("Box", activity: .duplicating)
        #expect(MachineListing.statusLine(for: machine) == "Duplicating…")
    }

    @Test func runningMachineShowsFileTransferAndGuestToolsProgress() {
        let transfer = FileTransferProgress(
            direction: .toGuest, itemCount: 1, itemName: "notes.txt",
            bytesTransferred: 500, totalBytes: 1000
        )
        let dropping = machineSnapshot("Box", state: .running, fileTransfer: transfer)
        #expect(MachineListing.statusLine(for: dropping, address: "192.168.64.2") == "Copying “notes.txt” to guest… 50%")

        let tools = GuestToolsProgress(status: "Downloading drivers for Windows", fraction: 0.4)
        let installing = machineSnapshot("Box", state: .running, guestToolsProgress: tools)
        #expect(MachineListing.statusLine(for: installing, address: "192.168.64.2") == "Downloading drivers for Windows… 40%")
    }

    @Test func theHeadlineCountsMachines() {
        #expect(MachineListing.headline(running: 0, total: 0) == "No virtual machines")
        #expect(MachineListing.headline(running: 0, total: 1) == "1 virtual machine")
        #expect(MachineListing.headline(running: 0, total: 3) == "3 virtual machines")
        #expect(MachineListing.headline(running: 2, total: 5) == "2 of 5 running")
        #expect(MachineListing.headline(running: 1, total: 1) == "1 of 1 running")
    }
}

@MainActor
@Suite struct PendingMessageTests {
    @Test func nothingToSayIsNothingToShow() {
        let machine = machineSnapshot("Box")

        #expect(PendingMessage.next(general: nil, machines: [machine], openWindows: []) == nil)
    }

    @Test func aProblemOfTheAppsComesBeforeAMachines() {
        let machine = machineSnapshot("Box", error: VMErrorInfo(title: "Couldn't start", message: "…"))
        let general = VMErrorInfo(title: "No network", message: "…")

        let first = PendingMessage.next(general: general, machines: [machine], openWindows: [])
        #expect(first?.info.id == general.id)
        guard case .general = first else {
            Issue.record("An app-wide problem should come as one.")
            return
        }
    }

    @Test func aMachineWithItsWindowOpenSaysItThere() {
        let shown = machineSnapshot("Shown", error: VMErrorInfo(title: "Shown's", message: "…"))
        let hidden = machineSnapshot("Hidden", notice: VMErrorInfo(title: "Hidden's", message: "…", copyableText: "sudo sh install.sh"))

        let next = PendingMessage.next(general: nil, machines: [shown, hidden], openWindows: [shown.id])

        #expect(next?.info.title == "Hidden's")
        #expect(next?.info.copyableText == "sudo sh install.sh")
        guard case .machine(let machine, _) = next else {
            Issue.record("A machine's notice should come with its machine.")
            return
        }
        #expect(machine.id == hidden.id)
        #expect(PendingMessage.next(general: nil, machines: [shown, hidden], openWindows: [shown.id, hidden.id]) == nil)
    }

    @Test func aRequestFailureSurvivesStreamUpdatesAndLeavesTheNoticeToBeRead() throws {
        let client = ClientModel()
        let machine = machineSnapshot("Box", notice: VMErrorInfo(title: "A notice", message: "…"))
        client.apply(.machine(machine))
        let failure = VMErrorInfo(title: "An error", message: "…")
        client.report(failure, for: machine.id)
        client.apply(.machine(machineSnapshot("Renamed", id: machine.id, notice: machine.notice)))

        let error = try #require(PendingMessage.next(general: nil, machines: client.machines, openWindows: [], errors: client.machineErrors))
        #expect(error.info.id == failure.id)
        #expect(!error.isNotice)

        client.dismiss(error.info, for: machine.id)
        let notice = try #require(PendingMessage.next(general: nil, machines: client.machines, openWindows: [], errors: client.machineErrors))
        #expect(notice.info.id == machine.notice?.id)
        #expect(notice.isNotice)
    }

    @Test func aProblemOfTheAppsIsNoNotice() {
        let message = PendingMessage.next(general: VMErrorInfo(title: "No network", message: "…"), machines: [], openWindows: [])
        #expect(message?.isNotice == false)
    }
}

@MainActor
@Suite struct PanelScrollAreaTests {
    private static let rowHeight: CGFloat = 40
    private static let frameHeight: CGFloat = 90

    /// The list between a header and a footer, as it is in the panel.
    private func panelHeight(rows: Int, proposing proposal: CGSize) -> CGFloat {
        let panel = VStack(spacing: 0) {
            Color.clear.frame(height: 50)
            PanelScrollArea(maximumHeight: 200, scrollTarget: Int?.none) {
                VStack(spacing: 0) {
                    ForEach(0..<rows, id: \.self) { _ in Color.clear.frame(height: Self.rowHeight) }
                }
            }
            Color.clear.frame(height: 40)
        }
        .frame(width: 360)
        return NSHostingController(rootView: panel).sizeThatFits(in: proposal).height
    }

    /// The menu bar makes the panel as small as its content allows. A list that could give way was
    /// left with no room at all, and the panel showed its header and its footer and nothing between.
    @Test func aShortListKeepsItsHeightInAPanelMadeAsSmallAsPossible() {
        #expect(panelHeight(rows: 1, proposing: .zero) == Self.frameHeight + Self.rowHeight)
        #expect(panelHeight(rows: 3, proposing: .zero) == Self.frameHeight + 3 * Self.rowHeight)
    }

    @Test func aShortListIsNoTallerInAPanelWithRoomToSpare() {
        #expect(panelHeight(rows: 3, proposing: CGSize(width: 360, height: 5000)) == Self.frameHeight + 3 * Self.rowHeight)
    }

    @Test func aLongListStopsAtItsLimitAndScrolls() {
        #expect(panelHeight(rows: 30, proposing: .zero) == Self.frameHeight + 200)
        #expect(panelHeight(rows: 30, proposing: CGSize(width: 360, height: 5000)) == Self.frameHeight + 200)
    }
}

@MainActor
@Suite struct DockPresenceTests {
    private typealias Window = DockPresence.WindowFacts

    @Test func aWindowToSwitchToPutsTheAppInTheDock() {
        #expect(DockPresence.wantsDockIcon(for: [Window(isOpen: true, canBecomeMain: true, isPanel: false)]))
    }

    @Test func theMenuBarItemAloneDoesNot() {
        // The item's own window, and the panel that drops down from it.
        let statusItem = Window(isOpen: true, canBecomeMain: false, isPanel: false)
        let panel = Window(isOpen: true, canBecomeMain: false, isPanel: true)

        #expect(!DockPresence.wantsDockIcon(for: []))
        #expect(!DockPresence.wantsDockIcon(for: [statusItem, panel]))
    }

    @Test func anAlertOrAFileDialogDoesNot() {
        #expect(!DockPresence.wantsDockIcon(for: [Window(isOpen: true, canBecomeMain: true, isPanel: true)]))
    }

    @Test func aWindowThatWasClosedDoesNot() {
        // SwiftUI keeps the window of a scene that was closed, to show it again.
        let closed = Window(isOpen: false, canBecomeMain: true, isPanel: false)
        let open = Window(isOpen: true, canBecomeMain: true, isPanel: false)

        #expect(!DockPresence.wantsDockIcon(for: [closed]))
        #expect(DockPresence.wantsDockIcon(for: [closed, open]))
    }

    /// Leaving the Dock while in front hands the front to another app, and macOS goes to the desktop
    /// that app is on: closing a machine's window threw the user onto another desktop.
    @Test func theAppInFrontStaysInTheDockWhenItsLastWindowCloses() {
        #expect(DockPresence.belongsInDock(hasWindows: false, isActive: true, isInDock: true))
    }

    @Test func itLeavesTheDockOnceTheUserHasMovedOn() {
        #expect(!DockPresence.belongsInDock(hasWindows: false, isActive: false, isInDock: true))
    }

    @Test func aWindowPutsItInTheDockWhetherInFrontOrNot() {
        #expect(DockPresence.belongsInDock(hasWindows: true, isActive: false, isInDock: false))
        #expect(DockPresence.belongsInDock(hasWindows: true, isActive: true, isInDock: true))
    }

    @Test func beingInFrontWithoutAWindowDoesNotPutItInTheDock() {
        // As it is while the panel is open, if that makes the app the one in front.
        #expect(!DockPresence.belongsInDock(hasWindows: false, isActive: true, isInDock: false))
    }
}
