import GuestChannel
import Observation
import QEMUEngine
import SwiftVMProtocol
import VMCore
import XPC

/// The app crops the whole display locally. Reporting windows is independent of
/// those crops, so the first guest window can open on an empty desktop.
@MainActor
final class DisplayWindows {
    private typealias Key = DisplayMessage
    private let machine: VirtualMachine
    private let display: QEMUDisplay
    private let send: (xpc_object_t) -> Void
    private var observation: Task<Void, Never>?

    init(machine: VirtualMachine, display: QEMUDisplay, send: @escaping (xpc_object_t) -> Void) {
        self.machine = machine
        self.display = display
        self.send = send
        display.reportWindows(true) { machine.agent.reportWindows($0) }
        observation = Task { [weak self, agent = machine.agent] in
            let lists = Observations { agent.windows }
            for await list in lists {
                guard let self, !Task.isCancelled else { break }
                self.send(Self.event(list))
            }
        }
    }

    func stop() {
        observation?.cancel()
        observation = nil
        display.setRegions(false)
        display.reportWindows(false) { machine.agent.reportWindows($0) }
    }

    static func event(_ list: GuestWindowList?) -> xpc_object_t {
        let message = displayMessage(Key.windows)
        xpc_dictionary_set_int64(message, Key.width, Int64(list?.width ?? 0))
        xpc_dictionary_set_int64(message, Key.height, Int64(list?.height ?? 0))
        let windows = xpc_array_create_empty()
        for window in list?.windows ?? [] {
            let item = xpc_dictionary_create_empty()
            xpc_dictionary_set_int64(item, Key.windowID, window.id)
            xpc_dictionary_set_double(item, Key.x, Double(window.x))
            xpc_dictionary_set_double(item, Key.y, Double(window.y))
            xpc_dictionary_set_int64(item, Key.width, Int64(window.width))
            xpc_dictionary_set_int64(item, Key.height, Int64(window.height))
            xpc_dictionary_set_string(item, Key.title, window.title)
            xpc_dictionary_set_bool(item, Key.focused, window.isFocused)
            xpc_dictionary_set_bool(item, Key.popup, window.isPopup)
            xpc_dictionary_set_bool(item, Key.maximized, window.isMaximized)
            xpc_dictionary_set_bool(item, Key.resizable, window.isResizable)
            xpc_array_append_value(windows, item)
        }
        xpc_dictionary_set_value(message, Key.windows, windows)
        return message
    }

    static func hasRegions(_ message: xpc_object_t) -> Bool? {
        guard let regions = xpc_dictionary_get_array(message, Key.regions) else { return nil }
        let count = xpc_array_get_count(regions)
        guard count <= GuestWindowList.maximumWindows else { return nil }
        for index in 0..<count {
            guard let rect = xpc_array_get_dictionary(regions, index),
                  let id = xpc_dictionary_get_value(rect, Key.windowID), xpc_get_type(id) == XPC_TYPE_INT64,
                  position(rect) != nil, size(rect) != nil else { return nil }
        }
        return count > 0
    }

    private static func position(_ item: xpc_object_t) -> (Int, Int)? {
        func coordinate(_ key: String) -> Int? {
            guard let field = xpc_dictionary_get_value(item, key), xpc_get_type(field) == XPC_TYPE_DOUBLE,
                  let value = Int32(exactly: xpc_double_get_value(field).rounded(.towardZero)) else { return nil }
            return Int(value)
        }
        guard let x = coordinate(Key.x), let y = coordinate(Key.y) else { return nil }
        return (x, y)
    }

    private static func size(_ item: xpc_object_t) -> (Int, Int)? {
        let width = xpc_dictionary_get_int64(item, Key.width)
        let height = xpc_dictionary_get_int64(item, Key.height)
        guard (1...Int64(Int32.max)).contains(width), (1...Int64(Int32.max)).contains(height) else { return nil }
        return (Int(width), Int(height))
    }

    func receive(_ what: String, _ message: xpc_object_t) {
        guard let field = xpc_dictionary_get_value(message, Key.windowID), xpc_get_type(field) == XPC_TYPE_INT64 else { return }
        let id = xpc_int64_get_value(field)
        let agent = machine.agent
        let known = agent.windows?.windows.contains { $0.id == id } == true
        if what == Key.hitTest {
            let request = xpc_dictionary_get_int64(message, Key.request)
            let point = Self.position(message)
            Task { [weak self] in
                guard let self, observation != nil, (try? machine.drivableBackend()) != nil else { return }
                var titleBar = false
                if known, let (x, y) = point { titleBar = await agent.isTitleBar(of: id, x: x, y: y) }
                guard observation != nil else { return }
                let reply = displayMessage(Key.hit)
                xpc_dictionary_set_int64(reply, Key.request, request)
                xpc_dictionary_set_bool(reply, Key.titleBar, titleBar)
                send(reply)
            }
        } else if known {
            if what == Key.activateWindow {
                agent.activateWindow(id)
            } else if let (x, y) = Self.position(message) {
                if what == Key.moveWindow {
                    agent.moveWindow(id, x: x, y: y)
                } else if what == Key.resizeWindow, let (width, height) = Self.size(message) {
                    agent.resizeWindow(id, x: x, y: y, width: width, height: height)
                }
            }
        }
    }
}
