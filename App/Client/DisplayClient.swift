import AppKit
import SwiftVMProtocol
import XPC

extension DisplayMessage {
    static func string(_ message: xpc_object_t, _ key: String) -> String? {
        xpc_dictionary_get_string(message, key).map { String(cString: $0) }
    }

    /// The strings in the array under `key`: none when it is missing or holds anything else.
    static func strings(_ message: xpc_object_t, _ key: String) -> [String] {
        guard let array = xpc_dictionary_get_array(message, key) else { return [] }
        var strings: [String] = []
        for index in 0..<xpc_array_get_count(array) {
            guard let string = xpc_array_get_string(array, index) else { return [] }
            strings.append(String(cString: string))
        }
        return strings
    }

    static func rect(_ message: xpc_object_t) -> CGRect {
        CGRect(
            x: xpc_dictionary_get_double(message, x), y: xpc_dictionary_get_double(message, y),
            width: Double(xpc_dictionary_get_int64(message, width)), height: Double(xpc_dictionary_get_int64(message, height))
        )
    }

    static func setPoint(_ point: CGPoint, in message: xpc_object_t) {
        xpc_dictionary_set_double(message, x, point.x)
        xpc_dictionary_set_double(message, y, point.y)
    }
}

/// One attachment for the desktop or all the windows in a Seamless session.
final class DisplayClient {
    private typealias Key = DisplayMessage
    private let machineID: UUID
    private var peer: xpc_connection_t?
    private var connecting: Task<Void, Never>?
    private var retryDelay = Duration.seconds(1)
    private var slots: [Int64: DisplaySurface] = [:]
    private var fittingSize: DisplayPixels?
    private let views = NSHashTable<MachineDisplayView>.weakObjects()
    /// Copies out of the guest that the daemon hasn't finished, by request, and who waits for each.
    private var copies: [Int64: (Result<URL, any Error>) -> Void] = [:]
    private var lastCopy: Int64 = 0
    /// The number of the last catch of a drag out of the guest, by any of the views: the answer says which
    /// it answers.
    private var lastDragCatch: Int64 = 0
    private(set) var renderer: DisplayRenderer?
    private(set) var size = CGSize.zero
    private(set) var cursor: DisplayCursor?
    var capturesSystemKeys: Bool
    var onEnd: ((String?) -> Void)?
    var onAttach: (() -> Void)?
    var onFrame: (() -> Void)?
    var onWindowMessage: ((String, xpc_object_t) -> Void)?
    var onDisconnect: (() -> Void)?

    init(machineID: UUID, capturesSystemKeys: Bool) {
        self.machineID = machineID
        self.capturesSystemKeys = capturesSystemKeys
    }

    isolated deinit { stop() }

    func add(_ view: MachineDisplayView) {
        views.add(view)
        view.show()
        view.updateCursor()
    }

    func start() {
        guard peer == nil, connecting == nil else { return }
        connecting = Task { [weak self] in
            do {
                let renderer = try await DisplayRenderer.make()
                guard !Task.isCancelled else { return }
                self?.renderer = renderer
                self?.connect()
            } catch {
                if !Task.isCancelled { self?.end(error.localizedDescription) }
            }
        }
    }

    func stop() {
        connecting?.cancel()
        connecting = nil
        send(Key.detach)
        disconnect()
        renderer = nil
    }

    private func end(_ reason: String?) {
        stop()
        onEnd?(reason)
    }

    private func disconnect() {
        if let peer { xpc_connection_cancel(peer) }
        peer = nil
        slots.removeAll()
        size = .zero
        cursor = nil
        for view in views.allObjects { view.disconnected() }
        // The daemon that was copying them has gone, and won't say.
        let unfinished = copies.values
        copies = [:]
        for waiting in unfinished { waiting(.failure(CocoaError(.fileWriteUnknown))) }
        onDisconnect?()
    }

    /// Whether this point of the screen is over the guest's display, in any window that shows it.
    func shows(_ point: CGPoint) -> Bool {
        views.allObjects.contains { view in
            guard let window = view.window, window.isVisible else { return false }
            return window.convertToScreen(view.convert(view.visibleRect, to: nil)).contains(point)
        }
    }

    /// The number for a new catch of a drag out of the guest.
    func nextDragCatch() -> Int64 {
        lastDragCatch += 1
        return lastDragCatch
    }

    /// Has the daemon copy the file or folder at `path` in the guest, one that a drag out of it drags,
    /// to this Mac. `completion` gets where it is, in a folder of its own that it then belongs to.
    func copyOut(_ path: String, completion: @escaping (Result<URL, any Error>) -> Void) {
        guard peer != nil else { return completion(.failure(CocoaError(.fileWriteUnknown))) }
        lastCopy += 1
        let request = lastCopy
        copies[request] = completion
        send(Key.dragOut) { message in
            xpc_dictionary_set_string(message, Key.action, "copy")
            xpc_dictionary_set_int64(message, Key.request, request)
            xpc_dictionary_set_string(message, Key.path, path)
        }
    }

    /// Only a broken connection retries. A detach ends this run.
    private func connect(after delay: Duration = .zero) {
        connecting = Task { [weak self] in
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                let (service, hello) = try await DaemonConnection().displayService()
                guard let self, !Task.isCancelled else { return }
                guard let attach = Key.attach(machineID: machineID, hello: hello) else {
                    end("SwiftVM \(hello.programVersion) doesn't offer a compatible display.")
                    return
                }
                connecting = nil
                let connection = xpc_connection_create_mach_service(service, .main, 0)
                peer = connection
                let id = ObjectIdentifier(connection)
                xpc_connection_set_event_handler(connection) { [weak self] event in
                    // XPC delivers to the main queue. Neither the message nor its fields cross queues.
                    nonisolated(unsafe) let message = event
                    MainActor.assumeIsolated {
                        guard let self, let peer = self.peer, ObjectIdentifier(peer) == id else { return }
                        self.receive(message)
                    }
                }
                xpc_connection_activate(connection)
                xpc_connection_send_message(connection, attach)
                if let fittingSize { sendSize(fittingSize) }
                onAttach?()
            } catch {
                guard let self, !Task.isCancelled else { return }
                if delay == .zero { end(error.localizedDescription) }
                else { retry() }
            }
        }
    }

    private func retry() {
        let delay = retryDelay
        retryDelay = min(delay * 2, .seconds(30))
        connect(after: delay)
    }

    func send(_ name: String, _ fill: (xpc_object_t) -> Void = { _ in }) {
        guard let peer else { return }
        let message = xpc_dictionary_create_empty()
        xpc_dictionary_set_string(message, Key.what, name)
        fill(message)
        xpc_connection_send_message(peer, message)
    }

    func resize(_ size: DisplayPixels?) {
        guard size != fittingSize else { return }
        fittingSize = size
        if let size { sendSize(size) }
    }

    private func sendSize(_ size: DisplayPixels) {
        send(Key.resize) { message in
            xpc_dictionary_set_int64(message, Key.width, Int64(size.width))
            xpc_dictionary_set_int64(message, Key.height, Int64(size.height))
            xpc_dictionary_set_double(message, Key.scale, size.scale)
        }
    }

    private func receive(_ message: xpc_object_t) {
        if xpc_get_type(message) == XPC_TYPE_ERROR {
            disconnect()
            retry()
            return
        }
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY, let what = Key.string(message, Key.what) else { return }
        retryDelay = .seconds(1)
        switch what {
        case Key.detach:
            end(Key.string(message, Key.reason))
        case Key.surface:
            let slot = xpc_dictionary_get_int64(message, Key.slot)
            guard (0...2).contains(slot), let surface = DisplaySurface(message) else {
                end("The daemon sent an unsupported display surface.")
                return
            }
            slots[slot] = surface
        case Key.frameReady:
            guard let frame = slots[xpc_dictionary_get_int64(message, Key.slot)], let renderer else {
                end("The daemon sent a frame without a surface.")
                return
            }
            let sequence = xpc_dictionary_get_int64(message, Key.sequence)
            renderer.draw(frame) { [weak self, weak peer] success in
                guard let self, let peer, self.peer === peer else { return }
                send(Key.release) { xpc_dictionary_set_int64($0, Key.sequence, sequence) }
                guard success else { end("Metal couldn't draw the machine's display."); return }
                size = frame.visible.size
                onFrame?()
                for view in views.allObjects { view.show() }
            }
        case Key.cursor:
            cursor = DisplayCursor(message)
            for view in views.allObjects { view.updateCursor() }
        case Key.windows, Key.hit:
            onWindowMessage?(what, message)
        case Key.dropRefused:
            for view in views.allObjects { view.refuseDrop() }
        case Key.draggedOut:
            let paths = Key.strings(message, Key.paths)
            let names = Key.strings(message, Key.names)
            let copies = Key.strings(message, Key.copies).map { URL(fileURLWithPath: $0) }
            let request = xpc_dictionary_get_int64(message, Key.request)
            for view in views.allObjects where view.dragOut.isWatching {
                view.dragOut.caught(request, paths: paths, names: names, copies: copies)
            }
        case Key.draggedOutCopy:
            guard let waiting = copies.removeValue(forKey: xpc_dictionary_get_int64(message, Key.request)) else { return }
            if let path = Key.string(message, Key.path) {
                waiting(.success(URL(fileURLWithPath: path)))
            } else {
                let reason = Key.string(message, Key.error) ?? "The file didn't come out of the guest."
                waiting(.failure(CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: reason])))
            }
        default: break
        }
    }
}
