import AppKit
import Observation
import SwiftVMProtocol
import VMCore
import VZEngine
import XPC

/// The connection owns this attachment until detach, an XPC error or the end of this run.
@MainActor
final class DisplayAttachment {
    private typealias Key = DisplayMessage
    private var peer: xpc_connection_t?
    private let host: MachineHost
    private var display: VZDisplay?
    private var machine: VirtualMachine?
    private weak var backend: VZBackend?
    private var surfaces = DisplaySurfaces()
    private let cursor = DisplayCursor()
    private var observation: Task<Void, Never>?

    init(peer: xpc_connection_t, host: MachineHost) {
        self.peer = peer
        self.host = host
    }

    private var authorized: Bool {
        guard let backend, let machine else { return false }
        return (try? machine.drivableBackend()) === backend
    }

    func receive(_ message: xpc_object_t) {
        guard let peer else { return }
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY,
              DisplayListener.accepts(peerUID: { xpc_connection_get_euid(peer) }) else {
            detach(reply: false)
            return
        }
        let what = string(message, Key.what)
        if what == Key.detach { detach(); return }
        if what == Key.attach {
            guard display == nil, !host.isClosingDown, !host.isQuittingUnattended,
                  let id = UUID(uuidString: string(message, Key.machineID)),
                  let machine = host.library.machine(id: id),
                  let backend = try? machine.drivableBackend() as? VZBackend else { detach(); return }
            self.machine = machine
            self.backend = backend
            display = backend.attachDisplay { [weak self] surface, scale in
                guard let self, let peer = self.peer, authorized else { return }
                surfaces.offer(surface, scale: scale, to: peer)
            }
            cursor.replay(for: backend, to: peer)
            // Revoke access even if neither the picture nor the client's input changes.
            observation = Task { [weak self] in
                let access = Observations { self?.authorized == true }
                for await allowed in access where !allowed {
                    self?.detach()
                    break
                }
            }
            return
        }
        guard let display, authorized else { detach(); return }
        switch what {
        case Key.release:
            surfaces.release(xpc_dictionary_get_int64(message, Key.sequence), to: peer)
        case Key.focusLost:
            display.focusLost()
        case Key.resize:
            let width = xpc_dictionary_get_int64(message, Key.width)
            let height = xpc_dictionary_get_int64(message, Key.height)
            let scale = xpc_dictionary_get_double(message, Key.scale)
            guard (1...16384).contains(width), (1...16384).contains(height), scale.isFinite, scale > 0 else { return }
            display.resize(CGSize(width: Int(width), height: Int(height)), scale: scale) { [weak self] error in
                self?.machine?.lastError = VMErrorInfo(title: "Couldn't resize the display", message: error.localizedDescription)
            }
        default:
            do { try input(what, message, display) }
            catch { detach() }
        }
    }

    private func detach(reply: Bool = true) {
        guard let peer else { return }
        self.peer = nil
        observation?.cancel()
        cursor.stop()
        display?.detach()
        display = nil
        machine = nil
        surfaces = DisplaySurfaces()
        if reply {
            xpc_connection_send_message(peer, displayMessage(Key.detach))
            xpc_connection_send_barrier(peer) { xpc_connection_cancel(peer) }
        } else {
            xpc_connection_cancel(peer)
        }
    }

    private func string(_ message: xpc_object_t, _ key: String) -> String {
        xpc_dictionary_get_string(message, key).map { String(cString: $0) } ?? ""
    }

    private func input(_ what: String, _ message: xpc_object_t, _ display: VZDisplay) throws {
        func integer(_ key: String) -> Int { Int(xpc_dictionary_get_int64(message, key)) }
        func number(_ key: String) -> Double? {
            guard let field = xpc_dictionary_get_value(message, key), xpc_get_type(field) == XPC_TYPE_DOUBLE else { return nil }
            let value = xpc_double_get_value(field)
            return value.isFinite ? value : nil
        }
        let flags = NSEvent.ModifierFlags(rawValue: UInt(bitPattern: integer(Key.modifiers)))
        let action = string(message, Key.action)
        if what == Key.key {
            guard let field = xpc_dictionary_get_value(message, Key.keyCode), xpc_get_type(field) == XPC_TYPE_INT64,
                  let code = UInt16(exactly: xpc_int64_get_value(field)) else { return }
            let type: NSEvent.EventType
            switch action {
            case "down": type = .keyDown
            case "up": type = .keyUp
            case "flagsChanged": type = .flagsChanged
            default: return
            }
            try display.key(
                type, code: code, flags: flags, characters: string(message, Key.characters),
                ignoringModifiers: string(message, Key.charactersIgnoringModifiers), repeating: xpc_dictionary_get_bool(message, Key.isRepeat)
            )
            return
        }
        guard let x = number(Key.x), let y = number(Key.y) else { return }
        let point = CGPoint(x: x, y: y)
        let phase = NSEvent.Phase(rawValue: UInt(bitPattern: integer(Key.phase)))
        switch what {
        case Key.pointer:
            try display.pointer(
                action, at: point, buttons: integer(Key.buttons), button: integer(Key.button),
                count: min(3, max(1, integer(Key.clickCount))), flags: flags
            )
            if action == "enter", let peer { cursor.start(peer) }
            if action == "exit" { cursor.stop() }
        case Key.scroll:
            guard let dx = number(Key.deltaX), let dy = number(Key.deltaY), abs(dx) <= 1_000_000, abs(dy) <= 1_000_000 else { return }
            try display.scroll(
                at: point, delta: CGPoint(x: dx, y: dy), precise: xpc_dictionary_get_bool(message, Key.precise),
                phase: phase, momentum: NSEvent.Phase(rawValue: UInt(bitPattern: integer(Key.momentumPhase))), flags: flags
            )
        case Key.magnify:
            guard let amount = number(Key.magnification) else { return }
            display.magnify(at: point, by: amount, phase: phase, flags: flags)
        default: break
        }
    }
}
