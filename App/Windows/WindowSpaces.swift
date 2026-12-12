import AppKit

/// Brings the window that is opened next to the current desktop, including when it is open on another one.
///
/// A window that keeps `moveToActiveSpace` can't stay on a desktop the person isn't on: moving it to
/// another one in Mission Control doesn't hold. So the app's windows have it only from when one is asked
/// for until one becomes key, and otherwise stay on the desktop they are on.
final class WindowSpaces: NSObject {
    static let shared = WindowSpaces()

    /// Until when the windows follow the person, for a window that never becomes key: one that is
    /// already key, or one opened without bringing the app forward.
    private var deadline: ContinuousClock.Instant?

    func bringNextWindowToCurrentDesktop() {
        for window in appWindows {
            window.collectionBehavior.insert(.moveToActiveSpace)
        }
        if deadline == nil {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: nil
            )
        }
        let patience = Duration.seconds(2)
        let deadline = ContinuousClock.now + patience
        self.deadline = deadline
        Task {
            try? await Task.sleep(for: patience)
            if self.deadline == deadline {
                stopFollowing()
            }
        }
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        // The menu bar panel becomes key before the window it opens does. Stop after this turn, so the
        // window is still ordered onto this desktop with the flag set.
        guard !(notification.object is NSPanel) else { return }
        Task { stopFollowing() }
    }

    private func stopFollowing() {
        guard deadline != nil else { return }
        deadline = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        for window in appWindows {
            window.collectionBehavior.remove(.moveToActiveSpace)
        }
    }

    /// The windows to switch to. The menu bar item and its panel keep what AppKit gives them.
    private var appWindows: [NSWindow] {
        NSApp.windows.filter { $0.canBecomeMain && !($0 is NSPanel) }
    }
}
