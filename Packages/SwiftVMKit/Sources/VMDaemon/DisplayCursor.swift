import AppKit
import GuestChannel
import SwiftVMProtocol
import VZEngine
import XPC

@MainActor
final class DisplayCursor {
    private typealias Key = DisplayMessage
    // AppKit has one current cursor for the whole process. Only the most recent entry owns it.
    private static weak var current: DisplayCursor?
    private weak var backend: VZBackend?
    private var link: CADisplayLink?
    private var peer: xpc_connection_t?
    private var lastCursor: NSCursor?
    private var lastShape: Shape?

    func replay(for backend: VZBackend, to peer: xpc_connection_t) {
        self.backend = backend
        // Another viewer may already have the shape. Never sample outside pointer tracking
        // or carry a cursor across machines or restarts.
        if let source = Self.current, source.backend === backend, let shape = source.lastShape {
            send(shape, to: peer)
        }
    }

    func start(_ peer: xpc_connection_t) {
        Self.current?.stop()
        Self.current = self
        self.peer = peer
        link = NSScreen.main?.displayLink(target: self, selector: #selector(sample))
        link?.add(to: .main, forMode: .common)
        sample()
    }

    func stop() {
        link?.invalidate()
        link = nil
        peer = nil
        lastCursor = nil
    }

    /// Once per display refresh while the pointer is inside, read and compare one cursor
    /// reference. Rasterize only a new cursor and send only a changed shape or hotspot.
    @objc private func sample() {
        guard let peer else { return }
        let cursor = NSCursor.current
        guard cursor !== lastCursor else { return }
        lastCursor = cursor
        guard let shape = Shape(cursor), shape != lastShape else { return }
        send(shape, to: peer)
    }

    func send(_ cursor: GuestCursor?, to peer: xpc_connection_t) {
        guard let cursor, (1...1024).contains(cursor.width), (1...1024).contains(cursor.height),
              cursor.pixels.count == cursor.width * cursor.height * 4 else {
            lastShape = nil
            let message = displayMessage(Key.cursor)
            xpc_dictionary_set_bool(message, Key.visible, false)
            xpc_dictionary_set_string(message, Key.mode, "absolute")
            xpc_connection_send_message(peer, message)
            return
        }
        let hotspot = cursor.clampedHotspot
        let shape = Shape(width: cursor.width, height: cursor.height, hotspot: CGPoint(x: hotspot.x, y: hotspot.y), pixels: cursor.pixels)
        if shape != lastShape { send(shape, to: peer) }
    }

    private func send(_ shape: Shape, to peer: xpc_connection_t) {
        lastShape = shape
        let message = displayMessage(Key.cursor)
        xpc_dictionary_set_bool(message, Key.visible, true)
        xpc_dictionary_set_string(message, Key.mode, "absolute")
        xpc_dictionary_set_int64(message, Key.width, Int64(shape.width))
        xpc_dictionary_set_int64(message, Key.height, Int64(shape.height))
        xpc_dictionary_set_double(message, Key.hotspotX, shape.hotspot.x)
        xpc_dictionary_set_double(message, Key.hotspotY, shape.hotspot.y)
        shape.pixels.withUnsafeBytes { bytes in
            xpc_dictionary_set_data(message, Key.image, bytes.baseAddress!, bytes.count)
        }
        xpc_connection_send_message(peer, message)
    }

    private struct Shape: Equatable {
        let width: Int
        let height: Int
        let hotspot: CGPoint
        let pixels: Data

        init(width: Int, height: Int, hotspot: CGPoint, pixels: Data) {
            self.width = width
            self.height = height
            self.hotspot = hotspot
            self.pixels = pixels
        }

        @MainActor init?(_ cursor: NSCursor) {
            let image = cursor.image
            let size = image.size
            guard size.width > 0, size.height > 0, let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  (1...1024).contains(bitmap.width), (1...1024).contains(bitmap.height) else { return nil }
            width = bitmap.width
            height = bitmap.height
            // Scaling through points during a resize can give the same pixel two slightly
            // different floating-point coordinates.
            hotspot = CGPoint(
                x: (cursor.hotSpot.x * CGFloat(width) / size.width).rounded(),
                y: (cursor.hotSpot.y * CGFloat(height) / size.height).rounded()
            )
            guard let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            ), let bytes = context.data else { return nil }
            context.draw(bitmap, in: CGRect(x: 0, y: 0, width: width, height: height))
            pixels = Data(bytes: bytes, count: width * height * 4)
        }
    }
}
