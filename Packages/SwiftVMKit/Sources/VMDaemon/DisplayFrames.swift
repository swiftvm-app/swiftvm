import CoreGraphics
import IOSurface
import SwiftVMProtocol
import XPC

/// The consumer may still be reading the last picture on the GPU. Keep only the newest
/// replacement, with all the damage since the picture the consumer actually saw.
struct DisplayFrames<Picture> {
    struct Frame {
        let picture: Picture
        let sequence: Int64
        let damage: CGRect?
    }

    private let now: () -> ContinuousClock.Instant
    private var sequence: Int64 = 0
    private var inFlight: Frame?
    private var pending: Frame?
    private(set) var releaseDeadline: ContinuousClock.Instant?

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    var timedOut: Bool {
        guard let releaseDeadline else { return false }
        return now() >= releaseDeadline
    }

    mutating func offer(_ picture: Picture, damage: CGRect?) -> Frame? {
        var redraw = damage
        if let pending {
            // A full redraw anywhere in the skipped frames wins over a rectangle.
            redraw = pending.damage.flatMap { previous in damage.map { previous.union($0) } }
        }
        pending = Frame(picture: picture, sequence: sequence + 1, damage: redraw)
        return sendNext()
    }

    mutating func release(_ number: Int64) -> Frame? {
        guard inFlight?.sequence == number else { return nil }
        inFlight = nil
        releaseDeadline = nil
        return sendNext()
    }

    private mutating func sendNext() -> Frame? {
        guard inFlight == nil, let pending else { return nil }
        self.pending = nil
        sequence = pending.sequence
        inFlight = pending
        // Queuing a replacement or receiving a stale release can't extend this frame's time.
        releaseDeadline = now() + .seconds(2)
        return pending
    }
}

/// A slot may outlive many frames. Only a queued or in-flight picture holds a use count.
private final class DisplayPicture {
    let surface: IOSurface
    let format: DisplayPixelFormat
    let scale: Double
    let alpha: String

    init(_ surface: IOSurface, format: DisplayPixelFormat, scale: Double, alpha: String) {
        self.surface = surface
        self.format = format
        self.scale = scale
        self.alpha = alpha
        surface.incrementUseCount()
    }

    deinit { surface.decrementUseCount() }
}

struct DisplaySurfaces {
    private typealias Key = DisplayMessage
    private var frames = DisplayFrames<DisplayPicture>()
    private var slots: [(surface: IOSurface, scale: Double, alpha: String)] = []
    private var next = 0

    mutating func offer(_ surface: IOSurface, format: DisplayPixelFormat, scale: Double, damage: CGRect? = nil, alpha: String = "opaque", to peer: xpc_connection_t) {
        if let frame = frames.offer(DisplayPicture(surface, format: format, scale: scale, alpha: alpha), damage: damage) {
            send(frame, to: peer)
        }
    }

    var releaseDeadline: ContinuousClock.Instant? { frames.releaseDeadline }
    var timedOut: Bool { frames.timedOut }

    mutating func release(_ sequence: Int64, to peer: xpc_connection_t) {
        if let frame = frames.release(sequence) { send(frame, to: peer) }
    }

    private mutating func send(_ frame: DisplayFrames<DisplayPicture>.Frame, to peer: xpc_connection_t) {
        let surface = frame.picture.surface
        let scale = frame.picture.scale
        let alpha = frame.picture.alpha
        let slot: Int
        // VZ can wrap the same IOSurface in a different object on every swap. Retaining
        // the cached surface keeps its ID unique. Only the local slot goes over the wire.
        if let index = slots.firstIndex(where: { $0.surface.surfaceID == surface.surfaceID && $0.scale == scale && $0.alpha == alpha }) {
            slot = index
        } else {
            // VZ rotates among two or three surfaces and replaces them on resize.
            slot = next
            next = (next + 1) % 3
            if slot == slots.count { slots.append((surface, scale, alpha)) }
            else { slots[slot] = (surface, scale, alpha) }
            let declaration = displayMessage(Key.surface)
            xpc_dictionary_set_int64(declaration, Key.slot, Int64(slot))
            xpc_dictionary_set_value(declaration, Key.surface, IOSurfaceCreateXPCObject(surface))
            xpc_dictionary_set_int64(declaration, Key.width, Int64(surface.width))
            xpc_dictionary_set_int64(declaration, Key.height, Int64(surface.height))
            xpc_dictionary_set_string(declaration, Key.format, frame.picture.format.rawValue)
            xpc_dictionary_set_double(declaration, Key.scale, scale)
            xpc_dictionary_set_string(declaration, Key.orientation, "topDown")
            xpc_dictionary_set_string(declaration, Key.alpha, alpha)
            xpc_connection_send_message(peer, declaration)
        }
        let ready = displayMessage(Key.frameReady)
        xpc_dictionary_set_int64(ready, Key.slot, Int64(slot))
        xpc_dictionary_set_int64(ready, Key.sequence, frame.sequence)
        if let damage = frame.damage {
            let rect = xpc_dictionary_create_empty()
            xpc_dictionary_set_double(rect, Key.x, damage.minX)
            xpc_dictionary_set_double(rect, Key.y, damage.minY)
            xpc_dictionary_set_int64(rect, Key.width, Int64(damage.width))
            xpc_dictionary_set_int64(rect, Key.height, Int64(damage.height))
            xpc_dictionary_set_value(ready, Key.damage, rect)
        }
        xpc_connection_send_message(peer, ready)
    }
}
