import AppKit
import Observation
import QEMUEngine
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
    private var qemu: QEMUDisplay?
    private var windows: DisplayWindows?
    private var machine: VirtualMachine?
    private weak var backend: (any VMBackend)?
    private var surfaces = DisplaySurfaces()
    private var releaseTimer: Task<Void, Never>?
    private let cursor = DisplayCursor()
    private var observation: Task<Void, Never>?
    /// Files being dragged over the display, or the last that were.
    private var drop: FileDrop?
    private let dragsOut = DisplayDragOut()

    init(peer: xpc_connection_t, host: MachineHost) {
        self.peer = peer
        self.host = host
    }

    private var isCurrent: Bool {
        guard let backend, let machine else { return false }
        return machine.displayBackend === backend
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
            if let reason = Self.versionProblem(message) { detach(reason: reason); return }
            guard machine == nil, !host.isClosingDown, !host.isQuittingUnattended,
                  let id = UUID(uuidString: string(message, Key.machineID)),
                  let machine = host.library.machine(id: id),
                  let backend = machine.displayBackend else { detach(); return }
            self.machine = machine
            self.backend = backend
            if let backend = backend as? VZBackend {
                display = backend.attachDisplay { [weak self] surface, scale in
                    self?.offer(surface, scale: scale)
                } onError: { [weak self] error in
                    self?.detach(reason: error.localizedDescription)
                }
                cursor.replay(for: backend, to: peer)
            } else if let source = (backend as? QEMUBackend)?.displays {
                qemu = source.attach { [weak self] picture, scale, damage, alpha in
                    self?.offer(picture.surface, scale: scale, damage: damage, alpha: alpha)
                } cursor: { [weak self] shape in
                    guard let self, let peer = self.peer, isCurrent else { return }
                    cursor.send(shape, to: peer)
                }
            } else {
                detach()
                return
            }
            // Detach when the run ends even if the picture and input are idle.
            observation = Task { [weak self] in
                let access = Observations { self?.isCurrent == true }
                for await allowed in access where !allowed {
                    self?.detach()
                    break
                }
            }
            return
        }
        guard let machine, isCurrent else { detach(); return }
        switch what {
        case Key.release:
            guard !surfaces.timedOut else { detachForTimeout(); return }
            surfaces.release(xpc_dictionary_get_int64(message, Key.sequence), to: peer)
        case Key.focusLost:
            guard let drop, drop.holdsPointer else {
                display?.focusLost()
                qemu?.controls.focusLost()
                return
            }
            // A drag of files holds the guest's button down until they are there. What else is held is
            // let go of once it is over.
            Task { [weak self] in
                await drop.over()
                self?.display?.focusLost()
                self?.qemu?.controls.focusLost()
            }
        case Key.resize:
            let width = xpc_dictionary_get_int64(message, Key.width)
            let height = xpc_dictionary_get_int64(message, Key.height)
            let scale = xpc_dictionary_get_double(message, Key.scale)
            guard (1...16384).contains(width), (1...16384).contains(height), scale.isFinite, scale > 0 else { return }
            if let qemu, scale <= 16 { qemu.resize(width: Int(width), height: Int(height), scale: scale) }
            display?.resize(CGSize(width: Int(width), height: Int(height)), scale: scale) { [weak self] error in
                self?.machine?.lastError = VMErrorInfo(title: "Couldn't resize the display", message: error.localizedDescription)
            }
        case Key.regions:
            if let active = DisplayWindows.hasRegions(message) { qemu?.setRegions(active) }
        case Key.windows:
            guard let qemu else { return }
            if xpc_dictionary_get_bool(message, Key.enabled) {
                guard windows == nil, machine.canShowGuestWindows else { return }
                windows = DisplayWindows(machine: machine, display: qemu) { [weak self] event in
                    guard let self, let peer = self.peer, isCurrent else { return }
                    xpc_connection_send_message(peer, event)
                }
            } else {
                windows?.stop()
                windows = nil
            }
        case Key.activateWindow, Key.moveWindow, Key.resizeWindow, Key.hitTest:
            windows?.receive(what, message)
        case Key.drop:
            receiveDrop(message, for: machine)
        case Key.dragOut:
            let (qemu, display) = (qemu, display)
            dragsOut.receive(message, for: machine, isDropping: drop?.holdsPointer == true) { [weak self] input in
                if !Self.press(input, qemu: qemu, display: display) { self?.detach() }
            } reply: { [weak self] answer in
                // The app that asked, unless it has detached since.
                guard let peer = self?.peer else { return }
                xpc_connection_send_message(peer, answer)
            }
        default:
            do { try input(what, message) }
            catch { detach() }
        }
    }

    static func versionProblem(_ message: xpc_object_t) -> String? {
        guard let field = xpc_dictionary_get_value(message, Key.protocolVersion), xpc_get_type(field) == XPC_TYPE_INT64 else {
            return "Display attach requires protocol version \(ProtocolHello.currentVersion) as a signed integer."
        }
        let version = xpc_int64_get_value(field)
        guard version == ProtocolHello.currentVersion else {
            return "Unsupported display protocol version \(version). This daemon expects version \(ProtocolHello.currentVersion)."
        }
        return nil
    }

    private func offer(_ surface: IOSurface, scale: Double, damage: CGRect? = nil, alpha: String = "opaque") {
        guard let peer, isCurrent else { return }
        guard let format = DisplayPixelFormat(pixelFormat: surface.pixelFormat, bytesPerElement: surface.bytesPerElement) else {
            detach(reason: "Unsupported display pixel format.")
            return
        }
        surfaces.offer(surface, format: format, scale: scale, damage: damage, alpha: alpha, to: peer)
        // One sleeper per viewer checks the current frame at the previous deadline.
        // A busy display needs no task per frame and an idle one stops waking.
        guard releaseTimer == nil else { return }
        releaseTimer = Task { [weak self] in
            while let deadline = self?.surfaces.releaseDeadline {
                do { try await Task.sleep(until: deadline) } catch { return }
                if self?.surfaces.timedOut == true { self?.detachForTimeout(); return }
            }
            self?.releaseTimer = nil
        }
    }

    private func detachForTimeout() {
        detach(reason: "The viewer did not release a display frame within two seconds.")
    }

    private func detach(reply: Bool = true, reason: String? = nil) {
        guard let peer else { return }
        self.peer = nil
        releaseTimer?.cancel()
        observation?.cancel()
        cursor.stop()
        windows?.stop()
        windows = nil
        dragsOut.end()
        if let drop, drop.holdsPointer {
            // Files that were let go of are dropped once they are there, and the guest's button is let
            // go of then, not before: the drop goes on pressing it through the display.
            drop.cancel()
            let (qemu, display) = (qemu, display)
            Task {
                await drop.over()
                qemu?.detach()
                display?.detach()
            }
        } else {
            qemu?.detach()
            display?.detach()
        }
        drop = nil
        qemu = nil
        display = nil
        machine = nil
        surfaces = DisplaySurfaces()
        if reply {
            let message = displayMessage(Key.detach)
            if let reason { xpc_dictionary_set_string(message, Key.reason, reason) }
            xpc_connection_send_message(peer, message)
            xpc_connection_send_barrier(peer) { xpc_connection_cancel(peer) }
            // A hung peer's full receive queue can prevent the send barrier from running.
            if reason != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { xpc_connection_cancel(peer) }
            }
        } else {
            xpc_connection_cancel(peer)
        }
    }

    private func string(_ message: xpc_object_t, _ key: String) -> String {
        xpc_dictionary_get_string(message, key).map { String(cString: $0) } ?? ""
    }

    private func input(_ what: String, _ message: xpc_object_t) throws {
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
            qemu?.controls.key(type, code: code, flags: flags, repeating: xpc_dictionary_get_bool(message, Key.isRepeat))
            try display?.key(
                type, code: code, flags: flags, characters: string(message, Key.characters),
                ignoringModifiers: string(message, Key.charactersIgnoringModifiers), repeating: xpc_dictionary_get_bool(message, Key.isRepeat)
            )
            return
        }
        guard let x = number(Key.x), let y = number(Key.y) else { return }
        // A drag of files holds the guest's button down until they are there.
        if drop?.holdsPointer == true { return }
        let point = CGPoint(x: x, y: y)
        let phase = NSEvent.Phase(rawValue: UInt(bitPattern: integer(Key.phase)))
        switch what {
        case Key.pointer:
            if let qemu {
                guard ["enter", "move", "down", "drag", "up"].contains(action) else { return }
                qemu.controls.pointer(action, at: point, buttons: integer(Key.buttons), flags: flags)
                return
            }
            try display?.pointer(
                action, at: point, buttons: integer(Key.buttons), button: integer(Key.button),
                count: min(3, max(1, integer(Key.clickCount))), flags: flags
            )
            if action == "enter", let peer { cursor.start(peer) }
            if action == "exit" { cursor.stop() }
        case Key.scroll:
            guard let dx = number(Key.deltaX), let dy = number(Key.deltaY), abs(dx) <= 1_000_000, abs(dy) <= 1_000_000 else { return }
            qemu?.controls.scroll(
                at: point, delta: CGPoint(x: dx, y: dy), precise: xpc_dictionary_get_bool(message, Key.precise), startsGesture: phase == .began
            )
            try display?.scroll(
                at: point, delta: CGPoint(x: dx, y: dy), precise: xpc_dictionary_get_bool(message, Key.precise),
                phase: phase, momentum: NSEvent.Phase(rawValue: UInt(bitPattern: integer(Key.momentumPhase))), flags: flags
            )
        case Key.magnify:
            guard let amount = number(Key.magnification) else { return }
            display?.magnify(at: point, by: amount, phase: phase, flags: flags)
        default: break
        }
    }

    // MARK: Files dragged in

    private func receiveDrop(_ message: xpc_object_t, for machine: VirtualMachine) {
        let action = string(message, Key.action)
        // A drag that left has no place on the display.
        if action == "exit" {
            drop?.cancel()
            return
        }
        let x = xpc_dictionary_get_double(message, Key.x)
        let y = xpc_dictionary_get_double(message, Key.y)
        guard x.isFinite, y.isFinite else { return }
        let point = CGPoint(x: x, y: y)
        switch action {
        case "enter":
            let previous = drop
            previous?.cancel()
            var files: [URL] = []
            if let paths = xpc_dictionary_get_array(message, Key.paths) {
                for index in 0..<xpc_array_get_count(paths) {
                    guard let path = xpc_array_get_string(paths, index).map({ String(cString: $0) }), path.hasPrefix("/") else { continue }
                    files.append(URL(fileURLWithPath: path))
                }
            }
            let (qemu, display) = (qemu, display)
            let drop = FileDrop(files: files, at: point, machine: machine) { [weak self] input in
                if !Self.press(input, qemu: qemu, display: display) { self?.detach() }
            }
            drop.onRefusal = { [weak self, weak drop] _ in
                guard let self, let peer, drop != nil, self.drop === drop else { return }
                xpc_connection_send_message(peer, displayMessage(Key.dropRefused))
            }
            let transferID = UUID()
            drop.onProgress = { [weak machine] progress in
                machine?.setFileTransfer(progress, id: transferID)
            }
            drop.onFailure = { [weak machine] reason in
                guard let machine else { return }
                machine.lastError = VMErrorInfo(title: "Couldn't drop the files in “\(machine.name)”", message: reason)
            }
            self.drop = drop
            drop.start(after: previous)
        case "move":
            drop?.move(to: point)
        case "perform":
            drop?.drop(at: point)
        default:
            break
        }
    }

    /// Has the guest's pointer and left button do what a drag of files has them do, through the display
    /// the drag came over, which may have detached since. Returns `false` if the display failed.
    private static func press(_ input: FileDrop.Input, qemu: QEMUDisplay?, display: VZDisplay?) -> Bool {
        let (action, point, buttons): (String, CGPoint, Int) = switch input {
        case .move(let point): ("move", point, 0)
        case .press(let point): ("down", point, 1)
        case .drag(let point): ("drag", point, 1)
        case .release(let point): ("up", point, 0)
        }
        if let qemu {
            qemu.controls.pointer(action, at: point, buttons: buttons, flags: [])
            return true
        }
        do {
            try display?.pointer(action, at: point, buttons: buttons, button: action == "drag" || action == "move" ? 0 : 1, count: 1, flags: [])
            return true
        } catch {
            return false
        }
    }
}
