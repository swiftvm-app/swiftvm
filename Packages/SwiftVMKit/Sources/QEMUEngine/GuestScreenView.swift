import AppKit
import GuestChannel
import QuartzCore
import SwiftVMProtocol
import VMCore

/// Shows what a QEMU machine's display shows, and hands it what the Mac's keyboard and mouse do over it.
///
/// The picture is the surface the VNC client keeps it in, shown by a layer as it is, or a Metal view of
/// the SPICE display that draws it. Several views can show one machine: each shows its ``region`` of
/// the display, all of it unless told otherwise, and passes on places within that region. That is what
/// a window of one Windows app on the Mac is: a view of the part of the display that app's window is in.
@MainActor
public final class GuestScreenView: NSView, GuestRegionView {
    private let client: any GuestScreenInput
    private var displaySize: CGSize = .zero
    /// The part of the display shown, in its pixels from the top left corner. `nil` is all of it. What
    /// is see-through in the picture there shows what is behind the view, not black.
    public var region: CGRect? {
        didSet {
            layer?.backgroundColor = region == nil ? NSColor.black.cgColor : nil
            applyPicture()
            updateCursor()
            onRegionChange?(region)
        }
    }
    /// Shows a new ``region`` in a view that draws the picture itself: the SPICE display's.
    var onRegionChange: ((CGRect?) -> Void)?
    /// Lets go of what such a view draws with.
    var onClose: (() -> Void)?
    /// Send shortcuts such as Command-C to the guest, as the Windows key with C, instead of to the app's
    /// menus. Those macOS itself takes, Command-Tab for one, never come.
    public var capturesSystemKeys = true
    /// Ask the guest to make its display the size of the view whenever the view changes size.
    public var resizesGuest = false {
        didSet { requestFittingSize() }
    }
    /// Called with the size the guest's display would have to be to fill the view pixel for pixel,
    /// whenever that changes, whether or not ``resizesGuest`` asks the guest for it.
    var onFittingSize: ((DisplayPixels) -> Void)?

    private var picture: RFBClient.Picture?
    private var isClosed = false
    private var guestCursor: RFBClient.Cursor?
    /// The pointer the guest hands over for the Mac to draw, in its pixels: one its own display driver
    /// can't move at the Mac's speed. `nil` while the guest draws it itself, or hides it.
    private var guestPointer: GuestCursor?
    /// The last handed-over shape made into a cursor, and at what scale, so that one that hasn't changed
    /// isn't made again: resizing asks for it at every step.
    private var pointerCursor: (pointer: GuestCursor, scale: CGFloat, cursor: NSCursor)?
    private var cursor: NSCursor
    private let controls: ScreenControls
    private var buttons: RFBClient.Buttons = []
    private var resizeRequest: Task<Void, Never>?
    private var trackingArea: NSTrackingArea?
    /// Takes the release of a key pressed with Command, which AppKit keeps from the view, while the
    /// view has the keyboard.
    private var commandKeyUps: Any?

    /// A pointer that isn't there. Until the guest hands one over, it draws its own into the picture.
    private static let hiddenCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    public convenience init(client: RFBClient) {
        self.init(input: client)
    }

    init(input: any GuestScreenInput, content: NSView? = nil) {
        self.client = input
        controls = ScreenControls(input)
        cursor = Self.hiddenCursor
        super.init(frame: NSRect(x: 0, y: 0, width: 1024, height: 768))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .linear
        layerContentsRedrawPolicy = .never
        if let content {
            content.frame = bounds
            content.autoresizingMask = [.width, .height]
            addSubview(content)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var acceptsFirstResponder: Bool { true }
    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override public func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    public func close() {
        isClosed = true
        releaseEverything()
        onClose?()
        onClose = nil
        onRegionChange = nil
        withExtendedLifetime(picture) {
            picture = nil
            applyPicture()
        }
    }

    // MARK: The picture

    /// A completed picture. Keep it alive while the layer can still show it.
    func show(_ picture: RFBClient.Picture) {
        guard !isClosed else { return }
        let size = CGSize(width: picture.width, height: picture.height)
        let resized = displaySize != size
        withExtendedLifetime(self.picture) {
            self.picture = picture
            displaySize = size
            applyPicture()
        }
        if resized { updateCursor() }
    }

    func show(cursor: RFBClient.Cursor?) {
        guestCursor = cursor
        updateCursor()
    }

    /// Shows the pointer the guest hands over in place of its own, or none while it draws or hides it
    /// itself. The Mac moves it as it moves its own, at the speed of the pointer the user has.
    func show(pointer: GuestCursor?) {
        guard pointer != guestPointer else { return }
        guestPointer = pointer
        updateCursor()
    }

    private func updateCursor() {
        if let guestPointer {
            // A shape the Mac can't draw is no pointer at all, rather than a stale one.
            if pointerCursor?.pointer != guestPointer || pointerCursor?.scale != shownScale {
                pointerCursor = Self.cursor(for: guestPointer, scale: shownScale).map { (guestPointer, shownScale, $0) }
            }
            cursor = pointerCursor?.cursor ?? Self.hiddenCursor
        } else if let guestCursor {
            // The guest's cursor and hotspot are in pixels too. On Retina, two guest pixels usually
            // occupy one point of the view, just as they do in the rest of the picture.
            let scale = shownScale
            let size = NSSize(width: CGFloat(guestCursor.image.width) * scale, height: CGFloat(guestCursor.image.height) * scale)
            let image = NSImage(cgImage: guestCursor.image, size: size)
            let hotSpot = NSPoint(x: guestCursor.hotSpot.x * scale, y: guestCursor.hotSpot.y * scale)
            cursor = NSCursor(image: image, hotSpot: hotSpot)
        } else {
            cursor = Self.hiddenCursor
        }
        window?.invalidateCursorRects(for: self)
    }

    /// The shape as a cursor of the size its pixels take in the view. Windows' alpha cursors already have
    /// their alpha worked into their colours, as Core Graphics expects.
    static func cursor(for pointer: GuestCursor, scale: CGFloat) -> NSCursor? {
        guard pointer.isDrawable else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: pointer.pixels as CFData),
              let image = CGImage(
                  width: pointer.width, height: pointer.height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: pointer.width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              )
        else { return nil }
        let (x, y) = pointer.clampedHotspot
        return NSCursor(
            image: NSImage(
                cgImage: image,
                size: NSSize(width: CGFloat(pointer.width) * scale, height: CGFloat(pointer.height) * scale)
            ),
            hotSpot: NSPoint(x: CGFloat(x) * scale, y: CGFloat(y) * scale)
        )
    }

    override public func resetCursorRects() {
        addCursorRect(bounds, cursor: cursor)
    }

    private func applyPicture() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = picture?.surface
        if let picture, let region {
            let width = Double(picture.width)
            let height = Double(picture.height)
            // The layer counts up from the bottom of the picture, the region down from its top.
            layer.contentsRect = CGRect(
                x: region.minX / width, y: (height - region.maxY) / height, width: region.width / width, height: region.height / height
            )
        } else {
            layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        CATransaction.commit()
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateCursor()
        requestFittingSize()
    }

    /// A window moved to another display can change pixel density without changing its size in points.
    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestFittingSize()
    }

    /// The guest draws at the view's backing resolution; Windows' own Scale setting controls text
    /// size. Asking for points instead stretches a low-resolution picture on a Retina display.
    private func requestFittingSize() {
        resizeRequest?.cancel()
        guard resizesGuest || onFittingSize != nil, region == nil, window != nil else { return }
        let size = convertToBacking(bounds).size
        let scale = window?.backingScaleFactor ?? 1
        resizeRequest = Task { [client, resizesGuest, weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            // Even sizes: some drivers round odd ones down and then don't fit.
            let fitting = DisplayPixels(width: Int(size.width) & ~1, height: Int(size.height) & ~1, scale: scale)
            self?.onFittingSize?(fitting)
            if resizesGuest {
                client.requestSize(width: fitting.width, height: fitting.height, scale: scale)
            }
        }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        requestFittingSize()
    }

    // MARK: Places

    func show(size: CGSize) {
        let resized = displaySize != size
        displaySize = size
        if resized { updateCursor() }
    }

    /// The rectangle in the view that the shown part of the picture takes up, letterboxed as the layer
    /// shows it.
    private var shownRect: CGRect {
        let shown = region ?? CGRect(origin: .zero, size: displaySize)
        guard shown.width > 0, shown.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / shown.width, bounds.height / shown.height)
        let size = CGSize(width: shown.width * scale, height: shown.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// How many points of the view a pixel of the shown part of the picture takes up.
    private var shownScale: CGFloat {
        let pixels = region?.width ?? (picture.map { CGFloat($0.width) } ?? displaySize.width)
        return pixels > 0 ? shownRect.width / pixels : 1
    }

    /// The pixel of the display under a point of the view. The view counts up from its bottom, and the
    /// display down from its top.
    private func pixel(at point: NSPoint) -> (x: Int, y: Int)? {
        guard displaySize.width > 0, displaySize.height > 0 else { return nil }
        let shown = region ?? CGRect(origin: .zero, size: displaySize)
        let rect = shownRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        let x = shown.minX + (point.x - rect.minX) / rect.width * shown.width
        let y = shown.minY + (rect.maxY - point.y) / rect.height * shown.height
        return (Int(x.rounded(.down)), Int(y.rounded(.down)))
    }

    // MARK: The mouse

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        // One of several windows of a guest's apps shows where the pointer is over it before it is
        // clicked into, as a window of a Mac app would.
        let activity: NSTrackingArea.Options = region == nil ? .activeInKeyWindow : .activeInActiveApp
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, activity, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    private func sendPointer(_ event: NSEvent, action: String = "move") {
        guard let place = pixel(at: convert(event.locationInWindow, from: nil)) else { return }
        controls.pointer(action, at: CGPoint(x: place.x, y: place.y), buttons: Int(buttons.rawValue), flags: event.modifierFlags)
    }

    override public func mouseMoved(with event: NSEvent) { sendPointer(event) }
    override public func mouseDragged(with event: NSEvent) { sendPointer(event) }
    override public func rightMouseDragged(with event: NSEvent) { sendPointer(event) }
    override public func otherMouseDragged(with event: NSEvent) { sendPointer(event) }

    override public func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        buttons.insert(.left)
        sendPointer(event, action: "down")
    }

    override public func mouseUp(with event: NSEvent) {
        buttons.remove(.left)
        sendPointer(event)
    }

    override public func rightMouseDown(with event: NSEvent) {
        buttons.insert(.right)
        sendPointer(event)
    }

    override public func rightMouseUp(with event: NSEvent) {
        buttons.remove(.right)
        sendPointer(event)
    }

    override public func otherMouseDown(with event: NSEvent) {
        buttons.insert(.middle)
        sendPointer(event)
    }

    override public func otherMouseUp(with event: NSEvent) {
        buttons.remove(.middle)
        sendPointer(event)
    }

    override public func scrollWheel(with event: NSEvent) {
        guard let place = pixel(at: convert(event.locationInWindow, from: nil)) else { return }
        controls.scroll(
            at: CGPoint(x: place.x, y: place.y), delta: CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY),
            precise: event.hasPreciseScrollingDeltas, startsGesture: event.phase == .began
        )
    }

    // MARK: The keyboard

    override public func keyDown(with event: NSEvent) { sendKey(event) }
    override public func keyUp(with event: NSEvent) { sendKey(event) }
    override public func flagsChanged(with event: NSEvent) { sendKey(event) }

    private func sendKey(_ event: NSEvent) {
        controls.key(event.type, code: event.keyCode, flags: event.modifierFlags, repeating: event.type == .keyDown && event.isARepeat)
    }

    /// Shortcuts that would go to the app's menus go to the guest instead, while it is meant to have them.
    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard capturesSystemKeys, window?.firstResponder === self, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        return true
    }

    override public func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        if commandKeyUps == nil {
            commandKeyUps = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
                let isTaken = MainActor.assumeIsolated { () -> Bool in
                    guard let self, event.modifierFlags.contains(.command), event.window === self.window,
                          self.window?.firstResponder === self
                    else { return false }
                    self.keyUp(with: event)
                    return true
                }
                return isTaken ? nil : event
            }
        }
        return true
    }

    override public func resignFirstResponder() -> Bool {
        releaseEverything()
        if let commandKeyUps {
            NSEvent.removeMonitor(commandKeyUps)
            self.commandKeyUps = nil
        }
        return super.resignFirstResponder()
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            releaseEverything()
        }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        if let newWindow {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowDidResignKey), name: NSWindow.didResignKeyNotification, object: newWindow
            )
        }
    }

    @objc private func windowDidResignKey() {
        releaseEverything()
    }

    private func releaseEverything() {
        buttons = []
        controls.focusLost()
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
