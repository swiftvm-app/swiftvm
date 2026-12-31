import AppKit
import GuestChannel
import IOSurface
import VMCore
import Virtualization

/// One viewer's input state. Automation uses the same view, but only automation needs
/// pauses between events to give the guest time to take them in.
@MainActor
package final class VZDisplay {
    private let id = UUID()
    private let desk: MachineDesk
    private let onDetach: () -> Void
    private var keys: Set<UInt16> = []
    private var modifiers: Set<UInt16> = []
    private var buttons = 0
    private var location = CGPoint.zero
    private var remainder = CGPoint.zero
    private var inside = false

    init(desk: MachineDesk, onFrame: @escaping (IOSurface, Double) -> Void, onError: @escaping (Error) -> Void, onDetach: @escaping () -> Void) {
        self.desk = desk
        self.onDetach = onDetach
        if desk.display == nil { desk.display = DeskDisplay(desk: desk) }
        desk.display?.add(id, onFrame: onFrame, onError: onError)
    }

    package func detach() {
        focusLost()
        if inside { tracking(.mouseExited, flags: []) }
        desk.display?.remove(id)
        onDetach()
    }

    package func resize(_ size: CGSize, scale: Double, onError: @escaping (Error) -> Void) {
        desk.display?.requestSize(size, scale: scale, from: id, onError: onError)
    }

    package func key(
        _ type: NSEvent.EventType, code: UInt16, flags: NSEvent.ModifierFlags,
        characters: String, ignoringModifiers: String, repeating: Bool
    ) throws {
        try desk.postKey(type, code, flags, characters: characters, ignoringModifiers: ignoringModifiers, repeating: repeating)
        switch type {
        case .keyDown: keys.insert(code)
        case .keyUp: keys.remove(code)
        case .flagsChanged:
            // A modifier can already be down on entry. Its side bit tells a release from a press.
            if let bit = Self.modifierBits[code], flags.rawValue & bit != 0 { modifiers.insert(code) }
            else { modifiers.remove(code) }
        default: break
        }
    }

    private static let modifierBits: [UInt16: UInt] = [
        0x38: 0x02, 0x3C: 0x04, 0x3B: 0x01, 0x3E: 0x2000, // Shift and Control.
        0x3A: 0x20, 0x3D: 0x40, 0x37: 0x08, 0x36: 0x10, // Option and Command.
        0x3F: NSEvent.ModifierFlags.function.rawValue,
    ]

    private static let mouseButtons: [Int: GuestPointer.Button] = [1: .left, 2: .middle, 4: .right]

    package func focusLost() {
        // On a broken connection there is no caller left. Still attempt every release.
        let none = NSEvent.ModifierFlags(rawValue: 0x100)
        for code in keys {
            try? desk.postKey(.keyUp, code, none, characters: "", ignoringModifiers: "", repeating: false)
        }
        for code in modifiers {
            try? desk.postKey(.flagsChanged, code, none, characters: "", ignoringModifiers: "", repeating: false)
        }
        for (bit, button) in Self.mouseButtons where buttons & bit != 0 {
            try? desk.postMouse(.up, button, at: location, flags: none, count: 1)
        }
        keys.removeAll()
        modifiers.removeAll()
        buttons = 0
        remainder = .zero
    }

    private func place(_ pixel: CGPoint) -> CGPoint {
        var size = desk.display?.pixels ?? .zero
        if size == .zero {
            size = desk.virtualMachine.graphicsDevices.first?.displays.first?.sizeInPixels ?? .zero
        }
        guard size.width > 0, size.height > 0 else { return location }
        let x = min(max(0, pixel.x), size.width - 1)
        let y = min(max(0, pixel.y), size.height - 1)
        return desk.place(CGPoint(x: x, y: y), in: size)
    }

    package func pointer(
        _ action: String, at pixel: CGPoint, buttons mask: Int, button: Int, count: Int, flags: NSEvent.ModifierFlags
    ) throws {
        location = place(pixel)
        switch action {
        case "enter":
            inside = true
            tracking(.mouseEntered, flags: flags)
            tracking(.cursorUpdate, flags: flags)
        case "exit":
            inside = false
            tracking(.mouseExited, flags: flags)
        case "move":
            try desk.postMouse(.moved, .left, at: location, flags: flags, count: 0)
        case "down", "up", "drag":
            // AppKit labels a drag with one button even when several are down.
            let bit: Int
            if button != 0 { bit = button }
            else if action == "drag" { bit = [1, 2, 4].first { mask & $0 != 0 } ?? 0 }
            else { bit = mask ^ buttons }
            guard let changed = Self.mouseButtons[bit] else { return }
            let kind: MachineDesk.MouseEvent = switch action {
            case "down": .down
            case "up": .up
            default: .dragged
            }
            try desk.postMouse(kind, changed, at: location, flags: flags, count: count)
            if action == "down" { buttons |= bit }
            if action == "up" { buttons &= ~bit }
        default: break
        }
    }

    private func tracking(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags) {
        guard let event = NSEvent.enterExitEvent(
            with: type, location: location, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: desk.window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
        ) else { return }
        switch type {
        case .mouseEntered: desk.view.mouseEntered(with: event)
        case .mouseExited: desk.view.mouseExited(with: event)
        default: desk.view.cursorUpdate(with: event)
        }
    }

    package func scroll(
        at pixel: CGPoint, delta: CGPoint, precise: Bool, phase: NSEvent.Phase, momentum: NSEvent.Phase, flags: NSEvent.ModifierFlags
    ) throws {
        if phase == .began { remainder = .zero }
        let factor = precise ? 1 : CGFloat(MachineDesk.pointsPerNotch)
        remainder.x += delta.x * factor
        remainder.y += delta.y * factor
        let x = Int32(remainder.x), y = Int32(remainder.y)
        remainder.x -= CGFloat(x)
        remainder.y -= CGFloat(y)
        guard x != 0 || y != 0 || !phase.isEmpty || !momentum.isEmpty else { return }
        let event = MachineDesk.event(at: place(pixel)) { _ in
            let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0)
            wheel?.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
            let scroll: Int64 = switch phase {
            case .began: 1
            case .changed, .stationary: 2
            case .ended: 4
            case .cancelled: 8
            case .mayBegin: 128
            default: 0
            }
            let inertia: Int64 = switch momentum {
            case .began: 1
            case .changed: 2
            case .ended, .cancelled: 3
            default: 0
            }
            wheel?.setIntegerValueField(.scrollWheelEventScrollPhase, value: scroll)
            wheel?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: inertia)
            return wheel
        }
        guard let event else { throw MachineDeskError.unavailable }
        desk.view.scrollWheel(with: event)
    }

    package func magnify(at pixel: CGPoint, by amount: CGFloat, phase: NSEvent.Phase, flags: NSEvent.ModifierFlags) {
        let event = MagnifyEvent()
        event.point = place(pixel)
        event.amount = amount
        event.gesturePhase = phase
        event.flags = flags
        event.number = desk.window.windowNumber
        desk.view.magnify(with: event)
    }
}

/// AppKit has event factories for keys and buttons, but none for magnification.
private final class MagnifyEvent: NSEvent {
    var point = CGPoint.zero
    var amount: CGFloat = 0
    var gesturePhase: NSEvent.Phase = []
    var flags: NSEvent.ModifierFlags = []
    var number = 0
    private let time = ProcessInfo.processInfo.systemUptime

    override var type: NSEvent.EventType { .magnify }
    override var timestamp: TimeInterval { time }
    override var locationInWindow: NSPoint { point }
    override var magnification: CGFloat { amount }
    override var phase: NSEvent.Phase { gesturePhase }
    override var modifierFlags: NSEvent.ModifierFlags { flags }
    override var windowNumber: Int { number }
}
