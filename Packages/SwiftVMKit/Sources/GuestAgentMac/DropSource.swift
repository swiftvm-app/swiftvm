import AppKit
import GuestChannel

/// Begins drags of files that the Mac is putting in this session, for them to be dropped wherever the
/// drag ends.
///
/// The Mac drags them in, and presses the mouse button as they come onto the screen. What takes that
/// press is a panel over the whole screen that is all but transparent, put up for it here: the drag
/// begins there, at once, and the panel steps aside for whatever the files are dropped on. The files
/// themselves arrive meanwhile, in the drop's folder, and the Mac lets go of the button once they are
/// all there.
@MainActor
final class DropSource: NSObject, NSDraggingSource {
    /// How long the panel waits for the press before it is taken down. The Mac presses as soon as it is
    /// told that the panel is up: one that waits longer has gone, and would leave the screen covered.
    private static let patience: TimeInterval = 5
    /// How long a drop waits for the drag before it to end. The Mac readies the next drop as it lets go of
    /// the one before, whose drag goes on until what it was let go of over has taken the files. Shorter
    /// than the Mac waits for the answer.
    private static let lastDragsEnd: TimeInterval = 3
    /// Folders of drops that were dropped are left for whatever copies their files out of them, which can
    /// take a while. They are deleted when they are this old, as the next drop begins.
    private static let keptFor: TimeInterval = 24 * 60 * 60

    private var panel: NSPanel?
    private var drop: String?
    /// Whether the drag has begun, and hasn't ended.
    private var isDragging = false
    private var items: [URL] = []
    private var deadline: DispatchWorkItem?
    /// The drop that waits for the drag to end, and what stops it waiting when that takes too long.
    private var waiting: (continuation: CheckedContinuation<Void, Never>, limit: DispatchWorkItem)?
    private let folders: URL

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        folders = home.appending(path: GuestDropFolder.macOS, directoryHint: .isDirectory)
    }

    /// Makes the drop's folder with an empty file or folder in it for each item, which the files that
    /// arrive there take the place of, and puts up the panel for the drag to begin on.
    func ready(_ drop: String, items: [DroppedItem]) async throws {
        guard GuestDropFolder.isDrop(drop), !items.isEmpty, items.allSatisfy(\.hasPlainName) else {
            throw AgentFailure("That isn't a drop of files.")
        }
        if isDragging, waiting == nil {
            await withCheckedContinuation { continuation in
                let limit = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated { self?.stopWaiting() }
                }
                waiting = (continuation, limit)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.lastDragsEnd, execute: limit)
            }
        }
        // Its end is the end of the drop it began with.
        guard !isDragging else { throw AgentFailure("Files from the Mac are still being dropped.") }
        end()
        removeOldFolders()
        let folder = folders.appending(path: drop, directoryHint: .isDirectory)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        self.items = try items.map { item in
            let place = folder.appending(path: item.name, directoryHint: item.isFolder ? .isDirectory : .notDirectory)
            if item.isFolder {
                try files.createDirectory(at: place, withIntermediateDirectories: false)
            } else if !files.createFile(atPath: place.path, contents: nil) {
                throw AgentFailure("Couldn't make a place for “\(item.name)” in \(folder.path).")
            }
            return place
        }
        self.drop = drop
        let screen = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
        let panel = NSPanel(contentRect: screen, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        // The window server passes clicks, and drags, through what is entirely transparent.
        panel.backgroundColor = NSColor(white: 0, alpha: 0.01)
        panel.ignoresMouseEvents = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = PressCatcher(source: self)
        panel.orderFrontRegardless()
        // The press comes as soon as the Mac hears that the panel is up: it is on the screen before then.
        panel.display()
        self.panel = panel
        let deadline = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.cancel(drop) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience, execute: deadline)
        self.deadline = deadline
    }

    /// Calls off the drag of `drop`. One that hasn't begun is taken down. One that has ends as Escape ends
    /// it, with the files dropped nowhere. Deletes the drop's folder.
    func cancel(_ drop: String) {
        guard GuestDropFolder.isDrop(drop) else { return }
        if self.drop == drop {
            if isDragging {
                // The drag is this app's, and Escape ends it with nothing dropped. Escape on the guest's
                // keyboard would go to whichever app is in front, and covering the screen doesn't keep Finder
                // from taking the files, which it then fails to move. The folder goes as the drag ends.
                if let panel, let escape = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                    isARepeat: false, keyCode: MacKeys.escapeKey
                ) {
                    NSApp.postEvent(escape, atStart: true)
                }
                return
            }
            end()
        }
        // What is left is deleted with the old folders, as the next drop begins.
        try? FileManager.default.removeItem(at: folders.appending(path: drop, directoryHint: .isDirectory))
    }

    fileprivate func begin(with event: NSEvent, in view: NSView) {
        deadline?.cancel()
        deadline = nil
        guard !items.isEmpty else { return }
        let point = view.convert(event.locationInWindow, from: nil)
        let side = 64.0
        let dragged = items.enumerated().map { index, file in
            let item = NSDraggingItem(pasteboardWriter: file as NSURL)
            // A pile under the pointer, as a drag from Finder has it.
            let offset = Double(min(index, 4)) * 4
            let frame = CGRect(x: point.x - side / 2 + offset, y: point.y - side / 2 - offset, width: side, height: side)
            item.setDraggingFrame(frame, contents: NSWorkspace.shared.icon(forFile: file.path))
            return item
        }
        let session = view.beginDraggingSession(with: dragged, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
        isDragging = true
        // Whatever is under the drag takes the files, not the panel.
        panel?.ignoresMouseEvents = true
        panel?.alphaValue = 0
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Moved where it can be, as from a folder nobody needs any more: that takes no time, and no room.
        [.copy, .move, .generic]
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        MainActor.assumeIsolated {
            let drop = self.drop
            end()
            // Nothing took them.
            if operation.isEmpty, let drop {
                cancel(drop)
            }
        }
    }

    private func end() {
        deadline?.cancel()
        deadline = nil
        panel?.orderOut(nil)
        panel = nil
        drop = nil
        items = []
        isDragging = false
        stopWaiting()
    }

    private func stopWaiting() {
        guard let waiting else { return }
        self.waiting = nil
        waiting.limit.cancel()
        waiting.continuation.resume()
    }

    private func removeOldFolders() {
        let files = FileManager.default
        let old = Date(timeIntervalSinceNow: -Self.keptFor)
        guard let folders = try? files.contentsOfDirectory(at: folders, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for folder in folders {
            guard let changed = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, changed < old else { continue }
            try? files.removeItem(at: folder)
        }
    }
}

/// The panel's content: it takes the press, which begins the drag.
private final class PressCatcher: NSView {
    private weak var source: DropSource?

    init(source: DropSource) {
        self.source = source
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        source?.begin(with: event, in: self)
    }
}
