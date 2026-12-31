import Foundation
import XPC

/// One XPC dictionary per message, one connection per primary display. Integers are signed
/// Int64. Positions are doubles in guest pixels from the top left, before any client scaling.
public enum DisplayMessage {
    /// String naming the message.
    public static let what = "what"
    public static let attach = "attach"
    public static let detach = "detach"
    /// Optional string explaining why the daemon detached this viewer.
    public static let reason = "reason"
    public static let frameReady = "frame-ready"
    public static let release = "release"
    public static let cursor = "cursor"
    public static let key = "key"
    public static let pointer = "pointer"
    public static let scroll = "scroll"
    public static let magnify = "magnify"
    public static let focusLost = "focusLost"
    public static let resize = "resize"

    /// Integer giving the client's major protocol version on attach.
    public static let protocolVersion = "protocolVersion"
    /// String containing the machine UUID to attach to.
    public static let machineID = "machineID"
    /// IOSurface XPC object. A surface message declares or replaces a slot before frame-ready.
    public static let surface = "surface"
    /// Integer local to this connection.
    public static let slot = "slot"
    /// Integer identifying the frame to release after the last GPU read, within two seconds.
    public static let sequence = "sequence"
    /// Integer dimensions in pixels for a surface, cursor, resize or rectangle.
    public static let width = "width"
    public static let height = "height"
    /// Double giving backing pixels per point.
    public static let scale = "scale"
    /// String naming a DisplayPixelFormat.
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

    /// A windows request sets enabled (boolean). A windows event gives the integer
    /// screen width and height and an array of window rectangles, front to back.
    public static let windows = "windows"
    public static let enabled = "enabled"
    /// String title and boolean attributes of each window in the array.
    public static let title = "title"
    public static let focused = "focused"
    public static let popup = "popup"
    public static let maximized = "maximized"
    public static let resizable = "resizable"
    /// Requests carry windowID. Move adds x and y, resize also adds width and height.
    public static let activateWindow = "activate-window"
    public static let moveWindow = "move-window"
    public static let resizeWindow = "resize-window"
    /// Hit-test adds x, y and a signed integer request number. The hit reply echoes
    /// the request number and gives the boolean titleBar result.
    public static let hitTest = "hit-test"
    public static let hit = "hit"
    public static let request = "request"
    public static let titleBar = "titleBar"

    /// Files dragged over the display from the Mac, with an action of enter, move, perform or exit, and
    /// x and y. Enter adds paths, an array of the files' paths on the Mac.
    public static let drop = "drop"
    public static let paths = "paths"
    /// From the daemon: the guest won't take the files being dragged over it.
    public static let dropRefused = "drop-refused"
    /// A drag in the guest that may leave it for the Mac, with an action. Catch, with a signed integer
    /// request number, has the guest watch for a drag of files as the button is held and moves. Hand-over
    /// says that the Mac's drag has taken over, and adds x and y, the guest's pixel to let go of its button
    /// at. Cancel says that the button was let go of without it, and abandon that the Mac's drag ended with
    /// nothing taking the files. Copy adds a request number and path, one of the paths dragged.
    public static let dragOut = "drag-out"
    /// From the daemon, when a drag of files that a catch watched for comes to an edge of the guest's
    /// screen: the paths in the guest, the names of the files there, and the paths on this Mac that their
    /// copies will be at, three arrays of strings. They are empty when the guest won't watch. It echoes the
    /// catch's request number.
    public static let draggedOut = "dragged-out"
    /// Where on this Mac the copies of files dragged out of a guest will be, once copied.
    public static let copies = "copies"
    public static let names = "names"
    /// From the daemon: a copy that drag-out asked for is done. It echoes the request number, and adds
    /// path, where the file is on this Mac, or error, why it isn't.
    public static let draggedOutCopy = "dragged-out-copy"
    public static let path = "path"
    public static let error = "error"

    public static func attach(machineID: UUID, hello: ProtocolHello) -> xpc_object_t? {
        guard hello.offers("display") else { return nil }
        let message = xpc_dictionary_create_empty()
        xpc_dictionary_set_string(message, what, attach)
        xpc_dictionary_set_string(message, self.machineID, machineID.uuidString)
        xpc_dictionary_set_int64(message, protocolVersion, Int64(ProtocolHello.currentVersion))
        return message
    }
}

/// A surface declaration must agree with both the pixel layout and the size of one pixel.
public enum DisplayPixelFormat: String {
    case bgra8, rgba8, rgba16Float

    public init?(pixelFormat: OSType, bytesPerElement: Int) {
        switch (pixelFormat, bytesPerElement) {
        case (0x4247_5241, 4): self = .bgra8
        case (0x5247_4241, 4): self = .rgba8
        case (0x5247_6841, 8): self = .rgba16Float
        default: return nil
        }
    }
}
