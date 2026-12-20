import AppKit
import SwiftVMProtocol
import UniformTypeIdentifiers
import XPC

/// Files dragged out of a guest onto this Mac.
///
/// Once the left button is held and has moved over the display, the guest watches the edges of its screen
/// for a drag of files, and the daemon says which files one brings there. While the Mac's pointer is
/// outside every part of the guest's display, the guest's is held at the nearest edge of its screen, so a
/// drag that leaves the guest comes there. As soon as both have happened, the Mac's own drag of the files
/// takes over under the pointer, and each file is copied out of the guest. Finder takes a file as a
/// promise, kept once the copy is there. Other apps take the copy itself, from where it will be: they can
/// read it once it is there.
@MainActor
final class GuestDragOut: NSObject, NSDraggingSource {
    private typealias Key = DisplayMessage

    /// What a drag in the guest drags: the paths of the files there, their names, and where their copies
    /// will be on this Mac.
    private struct Files {
        let paths: [String]
        let names: [String]
        let copies: [URL]
    }

    private enum Stage {
        /// The button was pressed over the display at this place in its window, and hasn't moved far.
        case pressed(CGPoint)
        /// The guest watches for a drag of files, asked by this request at `since`, and the files it caught
        /// if it has. The last event of the drag begins the Mac's. Where the guest's pointer is held while
        /// the Mac's is outside the guest's display, or nil while it is over it.
        case watching(request: Int64, files: Files?, last: NSEvent, edge: CGPoint?, since: ContinuousClock.Instant)
        /// Nothing more to do until the button is pressed again.
        case done
    }

    /// How far the pointer moves with the button held before the guest is asked to watch: a click that
    /// trembles is no drag.
    private static let dragDistance: CGFloat = 4
    /// How long the guest is trusted to watch: it stops a minute after it was asked, even with the button
    /// still held, and then nothing at its edges refuses the drop that hands a drag over. It is asked anew
    /// before then, on the next move.
    private static let watchFor: Duration = .seconds(45)

    /// Weak, as a Seamless window can close while its drag goes on.
    private weak var view: MachineDisplayView?
    private let client: DisplayClient
    private var stage = Stage.done
    /// The Mac's drag of the files, while it lasts, and the files it drags.
    private var session: (drag: NSDraggingSession, files: [GuestFilePromise])?

    init(view: MachineDisplayView, client: DisplayClient) {
        self.view = view
        self.client = client
    }

    var isWatching: Bool {
        if case .watching = stage { true } else { false }
    }

    /// The left button was pressed over the display.
    func pressed(_ event: NSEvent) {
        stage = .pressed(event.locationInWindow)
    }

    /// The pointer moved with the left button held, at `point`, the guest's pixel it is at or nearest to.
    /// Where the guest's pointer goes, or nil once the Mac's drag has taken over from the guest's.
    func dragged(_ event: NSEvent, at point: CGPoint) -> CGPoint? {
        switch stage {
        case .pressed(let start):
            guard hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= Self.dragDistance else { return point }
            watch(from: event)
        case .watching(_, _, _, _, let since) where ContinuousClock.now - since > Self.watchFor:
            watch(from: event)
        case .watching:
            break
        case .done:
            return point
        }
        guard case .watching(let request, let files, _, _, let since) = stage else { return point }
        let outside = view?.window.map { !client.shows($0.convertPoint(toScreen: event.locationInWindow)) } ?? false
        let edge = outside ? nearestEdge(to: point) : nil
        stage = .watching(request: request, files: files, last: event, edge: edge, since: since)
        if let files, let edge {
            begin(files, with: event, guestAt: edge)
            return nil
        }
        return edge ?? point
    }

    /// Has the guest watch for a drag of files, in place of what it watched for before, from `event` on.
    private func watch(from event: NSEvent) {
        let request = client.nextDragCatch()
        stage = .watching(request: request, files: nil, last: event, edge: nil, since: .now)
        client.send(Key.dragOut) { message in
            xpc_dictionary_set_string(message, Key.action, "catch")
            xpc_dictionary_set_int64(message, Key.request, request)
        }
    }

    /// The left button was let go of over no Mac drag.
    func released() {
        if isWatching { client.send(Key.dragOut) { xpc_dictionary_set_string($0, Key.action, "cancel") } }
        stage = .done
    }

    /// The daemon says what the guest's drag that catch `request` watched for drags: `paths` in the guest,
    /// named `names`, whose copies will be at `copies`.
    /// No files say that the guest won't watch: its pointer is the Mac's to the end of the drag.
    func caught(_ request: Int64, paths: [String], names: [String], copies: [URL]) {
        guard case .watching(let asked, nil, let last, let edge, let since) = stage, asked == request else { return }
        guard !paths.isEmpty, paths.count == names.count, paths.count == copies.count else {
            stage = .done
            return
        }
        let files = Files(paths: paths, names: names, copies: copies)
        stage = .watching(request: request, files: files, last: last, edge: edge, since: since)
        // The Mac's pointer left before the guest had said: the Mac's drag takes over now.
        if let edge, NSEvent.pressedMouseButtons & 1 != 0 { begin(files, with: last, guestAt: edge) }
    }

    /// The pixel on an edge of the guest's screen nearest to `point`, where a drag on its way out of the
    /// guest is caught.
    private func nearestEdge(to point: CGPoint) -> CGPoint {
        let size = client.size
        guard size.width > 0, size.height > 0 else { return point }
        let distances = [point.x, size.width - 1 - point.x, point.y, size.height - 1 - point.y]
        switch distances.indices.min(by: { distances[$0] < distances[$1] }) {
        case 0: return CGPoint(x: 0, y: point.y)
        case 1: return CGPoint(x: size.width - 1, y: point.y)
        case 2: return CGPoint(x: point.x, y: 0)
        default: return CGPoint(x: point.x, y: size.height - 1)
        }
    }

    /// Begins the Mac's drag of `files` from `event`, and has the guest let go of its button at `edge`,
    /// over what refuses the drop there: the guest's drag ends with nothing moved.
    private func begin(_ files: Files, with event: NSEvent, guestAt edge: CGPoint) {
        stage = .done
        guard let view else { return }
        let start = view.convert(event.locationInWindow, from: nil)
        let promises = files.paths.indices.map {
            GuestFilePromise(path: files.paths[$0], name: files.names[$0], copy: files.copies[$0], client: client)
        }
        let items = promises.enumerated().map { index, promise in
            let provider = GuestFileProvider(fileType: promise.type.identifier, delegate: promise)
            // The provider holds its delegate weakly, and the promise is kept until it is kept.
            provider.userInfo = promise
            let item = NSDraggingItem(pasteboardWriter: provider)
            // A pile under the pointer, as a drag from Finder has it.
            let offset = Double(min(index, 4)) * 4
            item.setDraggingFrame(
                CGRect(x: start.x - Self.iconSide / 2 + offset, y: start.y - Self.iconSide / 2 - offset, width: Self.iconSide, height: Self.iconSide),
                contents: nil
            )
            item.imageComponentsProvider = { Self.components(for: promise) }
            return item
        }
        let session = view.beginDraggingSession(with: items, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = items.count > 1 ? .pile : .default
        self.session = (session, promises)
        client.send(Key.dragOut) { message in
            xpc_dictionary_set_string(message, Key.action, "hand-over")
            Key.setPoint(edge, in: message)
        }
        view.handedOverDrag()
        for promise in promises {
            promise.copy { [weak self] in self?.copied(promise) }
        }
    }

    /// A file's copy is there, or couldn't be made: its label no longer says that it is being copied.
    private func copied(_ file: GuestFilePromise) {
        guard let session, let view, session.files.contains(where: { $0 === file }) else { return }
        session.drag.enumerateDraggingItems(options: [], for: view, classes: [GuestFileProvider.self], searchOptions: [:]) { item, _, _ in
            guard let provider = item.item as? GuestFileProvider, provider.userInfo as? GuestFilePromise === file else { return }
            item.imageComponentsProvider = { Self.components(for: file) }
        }
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // The guest keeps its files: these are copies.
        context == .outsideApplication ? .copy : []
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        let which = ObjectIdentifier(session)
        MainActor.assumeIsolated {
            guard let ended = self.session, ObjectIdentifier(ended.drag) == which else { return }
            self.session = nil
            // Nothing took the files: their copies have no use.
            if operation.isEmpty {
                ended.files.forEach { $0.abandon() }
                self.client.send(Key.dragOut) { xpc_dictionary_set_string($0, Key.action, "abandon") }
            }
        }
    }

    // MARK: Drag image

    private static let iconSide = 64.0

    /// The file's icon, and its name under it, as Finder drags a file.
    private static func components(for promise: GuestFilePromise) -> [NSDraggingImageComponent] {
        let icon = NSDraggingImageComponent(key: .icon)
        icon.contents = NSWorkspace.shared.icon(for: promise.type)
        icon.frame = CGRect(x: 0, y: 0, width: iconSide, height: iconSide)
        let label = NSDraggingImageComponent(key: .label)
        let text = NSAttributedString(string: promise.isCopying ? "\(promise.name) – copying…" : promise.name, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.white,
            .backgroundColor: NSColor.selectedContentBackgroundColor,
        ])
        let size = text.boundingRect(with: CGSize(width: 160, height: 32), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]).size
        let image = NSImage(size: CGSize(width: ceil(size.width), height: ceil(size.height)), flipped: false) { bounds in
            text.draw(with: bounds, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            return true
        }
        label.contents = image
        label.frame = CGRect(x: (iconSide - image.size.width) / 2, y: -image.size.height - 2, width: image.size.width, height: image.size.height)
        return [icon, label]
    }
}

/// A file in a guest that the Mac drags: a promise for apps that take one, such as Finder, and where its
/// copy will be for the others. Those look at what a drag brings as it comes over them, and take no
/// promise, nor anything only promised.
nonisolated final class GuestFileProvider: NSFilePromiseProvider {
    nonisolated override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [.fileURL]
    }

    nonisolated override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        guard type == .fileURL else { return super.pasteboardPropertyList(forType: type) }
        let promise = userInfo as? GuestFilePromise
        let copy: String? = MainActor.assumeIsolated { promise?.copyPlace.absoluteString }
        return copy
    }
}

/// A file in a guest that the Mac drags, and its copy out of the guest.
final class GuestFilePromise: NSObject, NSFilePromiseProviderDelegate {
    private enum Copy {
        /// Not asked for yet, or under way, with what waits for it.
        case copying([(Result<URL, any Error>) -> Void])
        case copied(Result<URL, any Error>)
    }

    /// What the file is taken for, by its name's extension. The guest doesn't say which are folders.
    let type: UTType
    let name: String
    /// Where the copy will be, once it is there whole.
    let copyPlace: URL
    private let path: String
    private let client: DisplayClient
    private var copy = Copy.copying([])
    /// Whether the drag ended with nothing taking the file.
    private var abandoned = false
    /// Where the files are moved to their places, off the main thread: they may be on another disk.
    private nonisolated static let moving: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(path: String, name: String, copy: URL, client: DisplayClient) {
        self.path = path
        self.name = name
        copyPlace = copy
        self.client = client
        let fileExtension = (name as NSString).pathExtension
        type = UTType(filenameExtension: fileExtension) ?? .data
    }

    var isCopying: Bool {
        if case .copying = copy { true } else { false }
    }

    /// Copies the file out of the guest, and calls `done` once the copy is there or has failed.
    func copy(done: @escaping () -> Void) {
        client.copyOut(path) { [self] result in
            guard case .copying(let waiting) = copy else { return }
            copy = .copied(result)
            for waiter in waiting { waiter(result) }
            if abandoned { discard() }
            done()
        }
    }

    /// The drag ended with nothing taking the file: its copy is deleted once it is there.
    func abandon() {
        abandoned = true
        discard()
    }

    private func discard() {
        guard case .copied(.success(let url)) = copy else { return }
        let folder = url.deletingLastPathComponent()
        Self.moving.addOperation { try? FileManager.default.removeItem(at: folder) }
    }

    private func whenCopied(_ body: @escaping (Result<URL, any Error>) -> Void) {
        switch copy {
        case .copying(let waiting): copy = .copying(waiting + [body])
        case .copied(let result): body(result)
        }
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        name
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        Self.moving
    }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void
    ) {
        // The files were dropped where a promise is taken: no other app has the copy.
        Task { @MainActor in
            whenCopied { result in
                Self.moving.addOperation {
                    completionHandler(Self.move(result, to: url))
                }
            }
        }
    }

    /// Moves the copy out of the guest to where it was dropped, and deletes the folder it was copied to.
    private nonisolated static func move(_ result: Result<URL, any Error>, to url: URL) -> (any Error)? {
        let copy: URL
        switch result {
        case .success(let value): copy = value
        case .failure(let error): return error
        }
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        do {
            try FileManager.default.moveItem(at: copy, to: url)
            return nil
        } catch {
            return error
        }
    }
}
