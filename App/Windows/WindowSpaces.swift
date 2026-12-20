import SwiftUI

/// SwiftUI opens a window by scene ID and, for a machine, its UUID. Keep the same pair on a view
/// in the window so that opening it on this desktop never moves another machine or its settings.
struct WindowSpaces: NSViewRepresentable {
    let id: String
    var machineID: UUID?

    private static let views = NSHashTable<WindowView>.weakObjects()

    static func bringToCurrentDesktop(id: String, machineID: UUID?) {
        guard let window = window(id: id, machineID: machineID), !window.isOnActiveSpace,
              window.collectionBehavior.insert(.moveToActiveSpace).inserted else { return }

        // A window can become key before the menu closes and AppKit moves it. Stop following
        // as soon as it appears, so switching apps leaves it on the desktop the person chose.
        let following = Following(window: window)
        following.observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated { following.stop() }
        }
        // A window opened in the background by the command-line tool can stay entirely covered.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { following.stop() }
    }

    /// A window that follows the person to the current desktop until it first appears there.
    private final class Following {
        let window: NSWindow
        var observer: (any NSObjectProtocol)?

        init(window: NSWindow) {
            self.window = window
        }

        func stop() {
            guard let observer else { return }
            self.observer = nil
            NotificationCenter.default.removeObserver(observer)
            window.collectionBehavior.remove(.moveToActiveSpace)
        }
    }

    static func window(id: String, machineID: UUID?) -> NSWindow? {
        for view in views.allObjects where view.id == id && view.machineID == machineID {
            // SwiftUI can reuse a closed window on its previous desktop.
            if let window = view.window { return window }
        }
        return nil
    }

    func makeNSView(context: Context) -> WindowView {
        let view = WindowView()
        Self.views.add(view)
        return view
    }

    func updateNSView(_ view: WindowView, context: Context) {
        view.id = id
        view.machineID = machineID
    }

    final class WindowView: NSView {
        var id: String?
        var machineID: UUID?
    }
}
