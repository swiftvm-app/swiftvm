import SwiftUI
import Testing
@testable import SwiftVM

@MainActor
@Suite struct WindowSpacesTests {
    /// A window on another desktop, without putting anything on the screen.
    private final class OtherDesktop: NSWindow {
        override var isOnActiveSpace: Bool { false }
    }

    private func window(_ id: String, for machineID: UUID) -> NSWindow {
        let window = OtherDesktop(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        window.contentView = NSHostingView(rootView: WindowSpaces(id: id, machineID: machineID))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    @Test func openingOneMachineLeavesTheOthersAndItsSettingsInPlace() {
        let id = UUID()
        let machine = window(WindowID.machine, for: id)
        let settings = window(WindowID.machineSettings, for: id)
        let other = window(WindowID.machine, for: UUID())

        WindowSpaces.bringToCurrentDesktop(id: WindowID.machine, machineID: id)

        #expect(machine.collectionBehavior.contains(.moveToActiveSpace))
        #expect(!settings.collectionBehavior.contains(.moveToActiveSpace))
        #expect(!other.collectionBehavior.contains(.moveToActiveSpace))

        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: other)
        #expect(machine.collectionBehavior.contains(.moveToActiveSpace))
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: machine)
        #expect(!machine.collectionBehavior.contains(.moveToActiveSpace))
    }

    @Test func aWindowOpenedInTheBackgroundStopsFollowingEvenIfItNeverBecomesVisible() async throws {
        let id = UUID()
        let machine = window(WindowID.machine, for: id)
        let behavior = machine.collectionBehavior
        WindowSpaces.bringToCurrentDesktop(id: WindowID.machine, machineID: id)
        try #require(machine.collectionBehavior.contains(.moveToActiveSpace))

        // Time out on the same queue as the fallback. Other tests can keep the main actor
        // busy until both deadlines have passed, before the fallback has had a turn.
        var timedOut = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { timedOut = true }
        while machine.collectionBehavior != behavior, !timedOut {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(machine.collectionBehavior == behavior)
    }
}
