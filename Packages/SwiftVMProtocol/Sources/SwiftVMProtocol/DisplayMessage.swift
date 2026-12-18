/// One XPC dictionary per message, one connection per primary display. Integers are signed
/// Int64. Positions are doubles in guest pixels from the top left, before any client scaling.
public enum DisplayMessage {
    /// String naming the message.
    public static let what = "what"
    public static let attach = "attach"
    public static let detach = "detach"
    public static let frameReady = "frame-ready"
    public static let release = "release"
    public static let cursor = "cursor"
    public static let key = "key"
    public static let pointer = "pointer"
    public static let scroll = "scroll"
    public static let magnify = "magnify"
    public static let focusLost = "focusLost"
    public static let resize = "resize"

    /// String containing the machine UUID to attach to.
    public static let machineID = "machineID"
    /// IOSurface XPC object. A surface message declares or replaces a slot before frame-ready.
    public static let surface = "surface"
    /// Integer local to this connection.
    public static let slot = "slot"
    /// Integer identifying the frame to release after the last GPU read.
    public static let sequence = "sequence"
    /// Integer dimensions in pixels for a surface, cursor, resize or rectangle.
    public static let width = "width"
    public static let height = "height"
    /// Double giving backing pixels per point.
    public static let scale = "scale"
    /// String, bgra8 or rgba8.
    public static let format = "format"
    /// String, topDown or bottomUp.
    public static let orientation = "orientation"
    /// String, opaque, premultiplied or backdropKey.
    public static let alpha = "alpha"
    /// Optional rectangle dictionaries with x, y, width and height. Absence means the full surface.
    public static let visibleRect = "visibleRect"
    public static let damage = "damage"

    /// Boolean indicating whether the client should show the cursor.
    public static let visible = "visible"
    /// String, absolute or relative.
    public static let mode = "mode"
    /// Optional data containing tightly packed premultiplied BGRA pixels.
    public static let image = "image"
    /// Optional doubles in cursor image pixels, supplied with the image.
    public static let hotspotX = "hotspotX"
    public static let hotspotY = "hotspotY"

    /// String, down, up or flagsChanged for keys, enter, exit, move, drag, down or up for pointers.
    public static let action = "action"
    /// Integer Mac virtual key code.
    public static let keyCode = "keyCode"
    /// Optional strings from the key event.
    public static let characters = "characters"
    public static let charactersIgnoringModifiers = "charactersIgnoringModifiers"
    /// Integer containing the raw AppKit modifier flags, including side bits.
    public static let modifiers = "modifiers"
    /// Boolean identifying a repeated key press.
    public static let isRepeat = "repeat"
    /// Doubles giving an absolute position or relative pointer motion.
    public static let x = "x"
    public static let y = "y"
    public static let dx = "dx"
    public static let dy = "dy"
    /// Integer mask and optional changed button, with left 1, middle 2 and right 4.
    public static let buttons = "buttons"
    public static let button = "button"
    /// Optional integer click count.
    public static let clickCount = "clickCount"
    /// Doubles in AppKit's scroll direction.
    public static let deltaX = "deltaX"
    public static let deltaY = "deltaY"
    /// Boolean distinguishing precise scrolling deltas from lines.
    public static let precise = "precise"
    /// Integers containing the raw AppKit gesture phases.
    public static let phase = "phase"
    public static let momentumPhase = "momentumPhase"
    /// Double giving the change in magnification.
    public static let magnification = "magnification"
    /// Array of rectangle dictionaries with signed integer guest window IDs.
    public static let regions = "regions"
    public static let windowID = "windowID"
}
