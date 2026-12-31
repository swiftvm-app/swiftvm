import AppKit
import Carbon.HIToolbox
import Metal
import SwiftVMProtocol
import XPC

/// A full desktop follows its window's backing size. A Seamless window follows the
/// guest's region instead, sharing the attachment and the rendered picture with its peers.
final class MachineDisplayView: NSView {
    let client: DisplayClient
    private let output = CAMetalLayer()
    private var requestingDrawable = false
    private var mapping: DisplayMapping?
    private var cursor = NSCursor.arrow
    private var tracking: NSTrackingArea?
    private var commandKeyUps: Any?
    private var capturesHotKeys = false
    private var hotKeyMode: UnsafeMutableRawPointer?
    private var sentKeys = false
    private var buttons = 0
    private var inside = false
    private var resizesGuest = false
    /// The guest won't take the files being dragged over it.
    private var refusesDrop = false
    /// Files that the guest drags off the display.
    private(set) lazy var dragOut = GuestDragOut(view: self, client: client)

    var region: CGRect? {
        didSet { if region != oldValue { show() } }
    }

    convenience init(machine: MachineSnapshot, onEnd: @escaping (String?) -> Void) {
        let client = DisplayClient(machineID: machine.id, capturesSystemKeys: machine.configuration.keyboard.capturesSystemKeys)
        client.onEnd = onEnd
        self.init(client: client)
        configure(machine.configuration)
    }

    init(client: DisplayClient, region: CGRect? = nil) {
        self.client = client
        self.region = region
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = region == nil ? NSColor.black.cgColor : nil
        output.isOpaque = region == nil
        output.framebufferOnly = false
        output.pixelFormat = .bgra8Unorm
        output.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        output.magnificationFilter = .nearest
        output.minificationFilter = .linear
        layer?.addSublayer(output)
        registerForDraggedTypes([.fileURL])
        client.add(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        restoreHotKeys()
        if let commandKeyUps { NSEvent.removeMonitor(commandKeyUps) }
    }

    func configure(_ configuration: VMConfiguration) {
        client.capturesSystemKeys = configuration.keyboard.capturesSystemKeys
        // QEMU takes menu equivalents only. VZ also takes macOS symbolic hot keys.
        capturesHotKeys = configuration.engine == .virtualization && client.capturesSystemKeys
        updateHotKeys()
        let resize = configuration.display.automaticallyResizes
            && (configuration.engine != .qemu || configuration.display.adapter != .framebuffer)
        if resizesGuest != resize {
            resizesGuest = resize
            requestSize()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        if region == nil { client.start() }
        requestSize()
        show()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if mapping == nil { show() }
        else { updateMapping() }
        requestSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestSize()
    }

    private func requestSize() {
        guard region == nil, let window else { return }
        guard resizesGuest else { client.resize(nil); return }
        // The daemon coalesces these once per display, including the even-size rule for QEMU.
        let size = convertToBacking(bounds).size
        guard size.width >= 1, size.height >= 1 else { return }
        client.resize(DisplayPixels(width: Int(size.width), height: Int(size.height), scale: window.backingScaleFactor))
    }

    private func updateMapping() {
        let screen = CGRect(origin: .zero, size: client.size)
        let pixels = region.map { $0.integral.intersection(screen) } ?? screen
        let next = DisplayMapping(pixels: pixels, bounds: bounds)
        guard next != mapping else { return }
        mapping = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        output.isHidden = next == nil
        if let next {
            output.device = client.renderer?.device
            output.frame = next.frame
            output.drawableSize = pixels.size
        }
        CATransaction.commit()
        updateCursor()
        updateHotKeys()
    }

    @objc func show() {
        updateMapping()
        guard window?.occlusionState.contains(.visible) == true, let mapping, !requestingDrawable else { return }
        guard let format = client.renderer?.outputFormat else { return }
        if output.pixelFormat != format {
            let hdr = format == .rgba16Float
            output.pixelFormat = format
            output.colorspace = CGColorSpace(name: hdr ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB)
            output.wantsExtendedDynamicRangeContent = hdr
        }
        requestingDrawable = true
        // The compositor can hold all drawables, particularly in a hidden window. Ask
        // off the main queue and always present the newest picture when one is free.
        // Only nextDrawable runs off main, once at a time. Layer mutations stay on main.
        nonisolated(unsafe) let layer = output
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            // Ownership passes directly to the main queue, with no other users.
            nonisolated(unsafe) let drawable = layer.nextDrawable()
            DispatchQueue.main.async {
                guard let self else { return }
                self.requestingDrawable = false
                guard let current = self.mapping, self.window != nil else { return }
                guard current.pixels.size == mapping.pixels.size, self.client.renderer?.outputFormat == format else { self.show(); return }
                if let drawable { self.client.renderer?.present(current.pixels, on: drawable) }
            }
        }
    }

    func disconnected() {
        restoreHotKeys()
        inside = false
        sentKeys = false
        buttons = 0
        updateMapping()
    }

    func updateCursor() {
        cursor = client.cursor?.cursor(pointsPerPixel: mapping?.pointsPerPixel ?? 1) ?? .arrow
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        if let mapping { addCursorRect(mapping.frame, cursor: cursor) }
    }

    // MARK: Pointer and gestures

    private typealias Key = DisplayMessage

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let activity: NSTrackingArea.Options = region == nil ? .activeInKeyWindow : .activeInActiveApp
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, activity, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { pointer(event, "enter") }
    override func mouseExited(with event: NSEvent) { pointer(event, "exit") }
    override func mouseMoved(with event: NSEvent) { pointer(event, "move") }
    override func mouseDragged(with event: NSEvent) {
        guard let mapping else { return }
        // A drag on its way out of the guest takes the guest's pointer to an edge, and the Mac's drag may
        // take over from it there.
        guard let pixel = dragOut.dragged(event, at: mapping.pixel(at: convert(event.locationInWindow, from: nil))) else { return }
        pointer(event, "drag", button: 1, at: pixel)
    }
    override func otherMouseDragged(with event: NSEvent) { pointer(event, "drag", button: 2) }
    override func rightMouseDragged(with event: NSEvent) { pointer(event, "drag", button: 4) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pointer(event, "down", button: 1)
        dragOut.pressed(event)
    }
    override func otherMouseDown(with event: NSEvent) { pointer(event, "down", button: 2) }
    override func rightMouseDown(with event: NSEvent) { pointer(event, "down", button: 4) }
    override func mouseUp(with event: NSEvent) {
        dragOut.released()
        pointer(event, "up", button: 1)
    }
    override func otherMouseUp(with event: NSEvent) { pointer(event, "up", button: 2) }
    override func rightMouseUp(with event: NSEvent) { pointer(event, "up", button: 4) }

    /// - Parameter pixel: Where the guest's pointer goes, if not where the Mac's is.
    private func pointer(_ event: NSEvent, _ action: String, button: Int = 0, at pixel: CGPoint? = nil) {
        guard let mapping else { return }
        let point = pixel ?? mapping.pixel(at: convert(event.locationInWindow, from: nil))
        if !inside && action != "exit" {
            inside = true
            sendPointer("enter", at: point, flags: event.modifierFlags)
        }
        if action == "enter" { return }
        if action == "exit" { inside = false }
        if action == "down" { buttons |= button }
        if action == "up" { buttons &= ~button }
        sendPointer(action, at: point, flags: event.modifierFlags, button: button, count: button == 0 ? 0 : event.clickCount)
    }

    private func sendPointer(_ action: String, at point: CGPoint, flags: NSEvent.ModifierFlags, button: Int = 0, count: Int = 0) {
        client.send(Key.pointer) { message in
            Key.setPoint(point, in: message)
            xpc_dictionary_set_string(message, Key.action, action)
            xpc_dictionary_set_int64(message, Key.modifiers, Int64(bitPattern: UInt64(flags.rawValue)))
            xpc_dictionary_set_int64(message, Key.buttons, Int64(buttons))
            xpc_dictionary_set_int64(message, Key.button, Int64(button))
            xpc_dictionary_set_int64(message, Key.clickCount, Int64(count))
        }
    }

    override func scrollWheel(with event: NSEvent) {
        gesture(event, Key.scroll) { message in
            xpc_dictionary_set_double(message, Key.deltaX, event.scrollingDeltaX)
            xpc_dictionary_set_double(message, Key.deltaY, event.scrollingDeltaY)
            xpc_dictionary_set_bool(message, Key.precise, event.hasPreciseScrollingDeltas)
            xpc_dictionary_set_int64(message, Key.momentumPhase, Int64(event.momentumPhase.rawValue))
        }
    }

    override func magnify(with event: NSEvent) {
        gesture(event, Key.magnify) { xpc_dictionary_set_double($0, Key.magnification, event.magnification) }
    }

    private func gesture(_ event: NSEvent, _ name: String, fill: (xpc_object_t) -> Void) {
        guard let mapping else { return }
        client.send(name) { message in
            Key.setPoint(mapping.pixel(at: convert(event.locationInWindow, from: nil)), in: message)
            xpc_dictionary_set_int64(message, Key.modifiers, Int64(bitPattern: UInt64(event.modifierFlags.rawValue)))
            xpc_dictionary_set_int64(message, Key.phase, Int64(event.phase.rawValue))
            fill(message)
        }
    }

    // MARK: Files dragged in

    // The guest's own drag drops them, wherever this one ends: the daemon has the guest's pointer follow
    // this one from the moment it comes over the display.

    override func wantsPeriodicDraggingUpdates() -> Bool { false }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        refusesDrop = false
        // Files dragged out of a guest are copies still being made, which no display takes.
        guard !(sender.draggingSource is GuestDragOut) else { return [] }
        let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !files.isEmpty, mapping != nil else { return [] }
        sendDrop("enter", sender) { message in
            let paths = xpc_array_create_empty()
            for file in files { xpc_array_set_string(paths, XPC_ARRAY_APPEND, file.path) }
            xpc_dictionary_set_value(message, Key.paths, paths)
        }
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !refusesDrop, mapping != nil, !(sender.draggingSource is GuestDragOut) else { return [] }
        sendDrop("move", sender)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        client.send(Key.drop) { xpc_dictionary_set_string($0, Key.action, "exit") }
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard !refusesDrop, mapping != nil else { return false }
        sendDrop("perform", sender)
        return true
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        // AppKit doesn't perform a drop that was refused. Let go of over the display, it says why.
        guard refusesDrop, bounds.contains(convert(sender.draggingLocation, from: nil)) else { return }
        refusesDrop = false
        sendDrop("perform", sender)
    }

    func refuseDrop() {
        refusesDrop = true
    }

    /// The Mac's drag of files that the guest dragged off the display has taken over: the left button is
    /// let go of over the guest, and the view hears nothing more of it.
    func handedOverDrag() {
        buttons &= ~1
    }

    private func sendDrop(_ action: String, _ sender: any NSDraggingInfo, fill: (xpc_object_t) -> Void = { _ in }) {
        guard let mapping else { return }
        let point = mapping.pixel(at: convert(sender.draggingLocation, from: nil))
        client.send(Key.drop) { message in
            xpc_dictionary_set_string(message, Key.action, action)
            Key.setPoint(point, in: message)
            fill(message)
        }
    }

    // MARK: Keyboard and focus

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        sentKeys = true
        client.key("down", code: event.keyCode, flags: event.modifierFlags, event: event)
    }

    override func keyUp(with event: NSEvent) { client.key("up", code: event.keyCode, flags: event.modifierFlags, event: event) }

    override func flagsChanged(with event: NSEvent) {
        sentKeys = true
        client.key("flagsChanged", code: event.keyCode, flags: event.modifierFlags)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard client.capturesSystemKeys, mapping != nil, window?.firstResponder === self, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        return true
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        // AppKit can still be installing the first responder during this call.
        DispatchQueue.main.async { [weak self] in self?.updateHotKeys() }
        // AppKit otherwise keeps the release of a key pressed with Command from the view.
        if commandKeyUps == nil {
            commandKeyUps = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
                let taken = MainActor.assumeIsolated {
                    guard let self, event.modifierFlags.contains(.command), event.window === self.window,
                          self.window?.firstResponder === self else { return false }
                    self.keyUp(with: event)
                    return true
                }
                return taken ? nil : event
            }
        }
        return true
    }

    override func resignFirstResponder() -> Bool {
        releaseKeys()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default
        if let window {
            center.removeObserver(self, name: nil, object: window)
            center.removeObserver(self, name: nil, object: NSApp)
            releaseKeys()
        }
        if let newWindow {
            center.addObserver(self, selector: #selector(focusLost), name: NSWindow.didResignKeyNotification, object: newWindow)
            center.addObserver(self, selector: #selector(focusLost), name: NSWindow.willCloseNotification, object: newWindow)
            center.addObserver(self, selector: #selector(focusLost), name: NSApplication.willResignActiveNotification, object: NSApp)
            center.addObserver(self, selector: #selector(updateHotKeys), name: NSWindow.didBecomeKeyNotification, object: newWindow)
            center.addObserver(self, selector: #selector(updateHotKeys), name: NSApplication.didBecomeActiveNotification, object: NSApp)
            center.addObserver(self, selector: #selector(show), name: NSWindow.didChangeOcclusionStateNotification, object: newWindow)
        } else {
            if region == nil { client.stop() }
        }
    }

    /// HIToolbox limits this mode to the frontmost process and restores it even on
    /// abnormal exit. Without permission the request has no effect and never prompts.
    @objc private func updateHotKeys() {
        guard capturesHotKeys, mapping != nil, NSApp.isActive, let window,
              window.isKeyWindow, window.firstResponder === self else {
            restoreHotKeys()
            return
        }
        if hotKeyMode == nil {
            hotKeyMode = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabledExceptUniversalAccess))
        }
    }

    private func restoreHotKeys() {
        if let hotKeyMode {
            PopSymbolicHotKeyMode(hotKeyMode)
            self.hotKeyMode = nil
        }
    }

    private func releaseKeys() {
        if let commandKeyUps {
            NSEvent.removeMonitor(commandKeyUps)
            self.commandKeyUps = nil
        }
        focusLost()
    }

    @objc private func focusLost() {
        restoreHotKeys()
        // A closing popup mustn't release another Seamless window's keys. Release
        // a drag at its last location before exit changes the daemon's pointer position.
        if region == nil || sentKeys || buttons != 0 {
            client.send(Key.focusLost)
            sentKeys = false
            buttons = 0
        }
        if inside {
            inside = false
            sendPointer("exit", at: .zero, flags: [])
        }
    }
}

extension DisplayClient {
    func key(_ action: String, code: UInt16, flags: NSEvent.ModifierFlags, event: NSEvent? = nil) {
        typealias Key = DisplayMessage
        send(Key.key) { message in
            xpc_dictionary_set_string(message, Key.action, action)
            xpc_dictionary_set_int64(message, Key.keyCode, Int64(code))
            xpc_dictionary_set_int64(message, Key.modifiers, Int64(bitPattern: UInt64(flags.rawValue)))
            xpc_dictionary_set_bool(message, Key.isRepeat, action == "down" && event?.isARepeat == true)
            if let text = event?.characters { xpc_dictionary_set_string(message, Key.characters, text) }
            if let text = event?.charactersIgnoringModifiers { xpc_dictionary_set_string(message, Key.charactersIgnoringModifiers, text) }
        }
    }
}
