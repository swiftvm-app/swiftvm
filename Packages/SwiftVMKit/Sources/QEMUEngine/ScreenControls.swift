import AppKit

@MainActor
package final class ScreenControls {
    private let client: any GuestScreenInput
    private var buttons: RFBClient.Buttons = []
    /// The PC keys that are down, by their scancode, to let go of when the view loses the keyboard.
    private var keysDown: Set<UInt16> = []
    private var modifiersDown: Set<UInt16> = []
    private var wheel = WheelNotches()
    private var controlClick = false
    /// Where the pointer was put last, in pixels of the display.
    private var lastPlace: (x: Int, y: Int)?

    init(_ client: any GuestScreenInput) {
        self.client = client
    }

    package func pointer(_ action: String, at point: CGPoint, buttons mask: Int, flags: NSEvent.ModifierFlags) {
        guard (0...7).contains(mask) else { return }
        var held = RFBClient.Buttons(rawValue: UInt8(mask))
        if action == "down", held.contains(.left), !buttons.contains(.left) {
            controlClick = flags.contains(.control) && modifiersDown.isEmpty
        }
        if !held.contains(.left) { controlClick = false }
        if controlClick {
            held.remove(.left)
            held.insert(.right)
        }
        let place = pixel(point)
        lastPlace = place
        buttons = held
        client.pointer(x: place.x, y: place.y, buttons: held)
    }

    private func pixel(_ point: CGPoint) -> (x: Int, y: Int) {
        (Int(min(max(point.x, 0), 65535)), Int(min(max(point.y, 0), 65535)))
    }

    package func scroll(at point: CGPoint, delta: CGPoint, precise: Bool, startsGesture: Bool) {
        let place = pixel(point)
        // The Mac has already turned the direction around if it is set to; what is left is the way
        // the user means to scroll, and a wheel turned up scrolls up in Windows too.
        let notches = wheel.notches(
            deltaX: delta.x, deltaY: delta.y,
            precise: precise, startsGesture: startsGesture
        )
        for _ in 0..<min(abs(notches.y), 10) {
            let turn: RFBClient.Buttons = notches.y > 0 ? .wheelUp : .wheelDown
            client.pointer(x: place.x, y: place.y, buttons: buttons.union(turn))
            client.pointer(x: place.x, y: place.y, buttons: buttons)
        }
        for _ in 0..<min(abs(notches.x), 10) {
            let turn: RFBClient.Buttons = notches.x > 0 ? .wheelLeft : .wheelRight
            client.pointer(x: place.x, y: place.y, buttons: buttons.union(turn))
            client.pointer(x: place.x, y: place.y, buttons: buttons)
        }
    }

    package func key(_ type: NSEvent.EventType, code: UInt16, flags: NSEvent.ModifierFlags, repeating: Bool) {
        switch type {
        case .keyDown: keyDown(code, repeating: repeating)
        case .keyUp: keyUp(code)
        case .flagsChanged: flagsChanged(code, flags: flags)
        default: break
        }
    }

    private func keyDown(_ key: UInt16, repeating: Bool) {
        // The guest repeats a key that is held by itself.
        guard !repeating, let code = PCKeys.scancode(forMacKey: key) else { return }
        keysDown.insert(code)
        client.key(code, down: true)
    }

    private func keyUp(_ key: UInt16) {
        guard let code = PCKeys.scancode(forMacKey: key), keysDown.remove(code) != nil else { return }
        client.key(code, down: false)
    }

    /// The bit of an event's modifier flags that says a modifier key is down, by the Mac's key code:
    /// the flags tell the left one from the right.
    private static let modifierBits: [UInt16: UInt] = [
        0x38: 0x02, 0x3C: 0x04, // Shift
        0x3B: 0x01, 0x3E: 0x2000, // Control
        0x3A: 0x20, 0x3D: 0x40, // Option
        0x37: 0x08, 0x36: 0x10, // Command
    ]

    private func flagsChanged(_ key: UInt16, flags: NSEvent.ModifierFlags) {
        guard let code = PCKeys.scancode(forMacKey: key) else { return }
        if key == 0x39 {
            // Caps Lock says when it changes, not when it is pressed and let go: each change is a press.
            client.key(code, down: true)
            client.key(code, down: false)
            return
        }
        guard let bit = Self.modifierBits[key] else { return }
        // Whether the key is down now, not that it changed: one that was held as the view got the
        // keyboard changes only once here, as it is let go, and isn't down in the guest.
        let isDown = flags.rawValue & bit != 0
        if isDown, modifiersDown.insert(code).inserted {
            client.key(code, down: true)
        } else if !isDown, modifiersDown.remove(code) != nil {
            client.key(code, down: false)
        }
    }

    /// Lets go of every key and button: what is held while the view loses the keyboard would otherwise
    /// stay held in the guest. Command-Tab away from the window does that.
    package func focusLost() {
        wheel = WheelNotches()
        // The Windows key let go of with nothing pressed in between opens the Start menu. Control in
        // between keeps it closed.
        let windowsKeys = [0x37, 0x36].compactMap { PCKeys.scancode(forMacKey: $0) }
        if !modifiersDown.isDisjoint(with: windowsKeys), let control = PCKeys.scancode(forMacKey: 0x3B), !modifiersDown.contains(control) {
            client.key(control, down: true)
            client.key(control, down: false)
        }
        for code in keysDown.union(modifiersDown) {
            client.key(code, down: false)
        }
        controlClick = false
        keysDown = []
        modifiersDown = []
        if !buttons.isEmpty, let lastPlace {
            buttons = []
            client.pointer(x: lastPlace.x, y: lastPlace.y, buttons: [])
        }
    }
}

/// Turns how far the Mac scrolls into whole notches of a wheel, which is all the guest's tablet has.
struct WheelNotches {
    /// How far a trackpad scrolls for one notch, in points. A notch scrolls Windows three lines, 60 to
    /// 100 points at the scale the guest is set to, so the page moves about as far as the fingers do.
    static let pointsPerNotch = 80.0

    /// How far toward its next notch the wheel is, on each axis, in notches.
    private var remainder: (x: Double, y: Double) = (0, 0)
    /// Whether the wheel hasn't turned yet in this gesture, on each axis.
    private var unturned = (x: true, y: true)

    /// The notches to turn for one scroll event. Positive is up, and to the left, as AppKit's deltas are.
    /// - Parameters:
    ///   - precise: The deltas are a trackpad's points, rather than a mouse wheel's lines.
    ///   - startsGesture: Fingers have just started scrolling, which also stops what was still coasting.
    mutating func notches(deltaX: Double, deltaY: Double, precise: Bool, startsGesture: Bool) -> (x: Int, y: Int) {
        if startsGesture {
            remainder = (0, 0)
            unturned = (true, true)
        }
        let perNotch = precise ? Self.pointsPerNotch : 1
        let x = Self.turn(&remainder.x, by: deltaX / perNotch, unturned: &unturned.x)
        let y = Self.turn(&remainder.y, by: deltaY / perNotch, unturned: &unturned.y)
        return (x, y)
    }

    private static func turn(_ remainder: inout Double, by notches: Double, unturned: inout Bool) -> Int {
        remainder += notches
        var turned = Int(remainder.rounded(.towardZero))
        if turned == 0, unturned, abs(remainder) >= 0.5 {
            // The first notch turns halfway to it, so that a short scroll still does something.
            turned = remainder > 0 ? 1 : -1
            remainder = 0
        } else {
            // After that it takes a whole notch either way, so that fingers that wobble as they
            // scroll, or as they lift, don't turn the wheel back and forth. What is left carries on,
            // into the coasting that follows the fingers too.
            remainder -= Double(turned)
        }
        if turned != 0 { unturned = false }
        return turned
    }
}
