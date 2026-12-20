import AppKit

/// Catches a drag of files on its way out of the screen to the Mac, and says what it drags.
///
/// The guest's mouse button is held and has moved. What goes up for it is a strip along each outer edge of
/// the screen, all but transparent, that takes drags of files. The Mac's pointer leaving the guest takes
/// the guest's to an edge, so a drag on its way out comes over a strip, which says what it drags. Whatever
/// is let go of over a strip is refused, so that the drag ends here with nothing moved, and the Mac drags
/// the files on from there.
@MainActor
final class DragCatcher {
    /// How long the strips stay up at most, should the button never be let go of.
    private static let longest: TimeInterval = 60
    /// How often the strips look whether the button is still held, while they are up. A drag that ends
    /// away from them ends without their hearing of it, and they would be in the way of what comes after.
    private static let buttonLook: TimeInterval = 0.1
    /// How wide a strip is. The guest's pointer stops on the screen's last pixel, which a point covers.
    private static let width: CGFloat = 1

    /// The strips: top, bottom, left and right. Made once and only hidden between catches, as a drag is
    /// slow to see a window that is new to it.
    private var strips: [NSPanel] = []
    /// Says what the drag drags, once.
    private var report: (([String]) -> Void)?
    private var tooLong: DispatchWorkItem?
    private var buttonWatch: (any DispatchSourceTimer)?

    /// Puts up the strips. `report` is called once, with the paths of the files, if a drag of files comes
    /// over one.
    func catchDrag(report: @escaping ([String]) -> Void) {
        end()
        self.report = report
        let screen = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
        let frames = [
            CGRect(x: screen.minX, y: screen.maxY - Self.width, width: screen.width, height: Self.width),
            CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: Self.width),
            CGRect(x: screen.minX, y: screen.minY, width: Self.width, height: screen.height),
            CGRect(x: screen.maxX - Self.width, y: screen.minY, width: Self.width, height: screen.height),
        ]
        if strips.isEmpty { strips = frames.map { Self.strip(at: $0, catcher: self) } }
        for (strip, frame) in zip(strips, frames) {
            strip.setFrame(frame, display: false)
            strip.orderFrontRegardless()
        }
        let tooLong = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.longest, execute: tooLong)
        self.tooLong = tooLong
        let watch = DispatchSource.makeTimerSource(queue: .main)
        watch.schedule(deadline: .now() + Self.buttonLook, repeating: Self.buttonLook, leeway: .milliseconds(20))
        watch.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                if NSEvent.pressedMouseButtons & 1 == 0 { self?.end() }
            }
        }
        watch.resume()
        buttonWatch = watch
    }

    fileprivate func caught(_ paths: [String]) {
        guard !paths.isEmpty, let report else { return }
        self.report = nil
        report(paths)
    }

    /// Takes the strips down.
    private func end() {
        report = nil
        tooLong?.cancel()
        tooLong = nil
        buttonWatch?.cancel()
        buttonWatch = nil
        for strip in strips { strip.orderOut(nil) }
    }

    private static func strip(at frame: CGRect, catcher: DragCatcher) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Over every window but the drag's own image: a drag looks for where it is dropped only below it.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.draggingWindow)) - 1)
        panel.isOpaque = false
        // The window server passes drags through what is entirely transparent.
        panel.backgroundColor = NSColor(white: 0, alpha: 0.01)
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = DropRefuser(catcher: catcher)
        return panel
    }
}

/// A strip's content: it sees what a drag over it drags, and takes none of it.
private final class DropRefuser: NSView {
    private weak var catcher: DragCatcher?

    init(catcher: DragCatcher) {
        self.catcher = catcher
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        catcher?.caught(files.map(\.path))
        return []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
}
