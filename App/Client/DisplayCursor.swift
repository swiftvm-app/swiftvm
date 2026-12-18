import AppKit
import SwiftVMProtocol
import XPC

struct DisplayCursor {
    private typealias Key = DisplayMessage
    private let image: CGImage?
    private let hotspot: CGPoint
    private static let hidden = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    init?(_ message: xpc_object_t) {
        guard xpc_dictionary_get_bool(message, Key.visible) else {
            image = nil
            hotspot = .zero
            return
        }
        let width = Int(xpc_dictionary_get_int64(message, Key.width))
        let height = Int(xpc_dictionary_get_int64(message, Key.height))
        let x = xpc_dictionary_get_double(message, Key.hotspotX)
        let y = xpc_dictionary_get_double(message, Key.hotspotY)
        var count = 0
        guard (1...1024).contains(width), (1...1024).contains(height), x.isFinite, y.isFinite,
              let bytes = xpc_dictionary_get_data(message, Key.image, &count), count == width * height * 4,
              let provider = CGDataProvider(data: Data(bytes: bytes, count: count) as CFData),
              let image = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: .byteOrder32Little.union(.init(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { return nil }
        self.image = image
        hotspot = CGPoint(x: min(max(x, 0), Double(width - 1)), y: min(max(y, 0), Double(height - 1)))
    }

    func cursor(pointsPerPixel scale: CGFloat) -> NSCursor {
        guard let image else { return Self.hidden }
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return NSCursor(image: NSImage(cgImage: image, size: size), hotSpot: CGPoint(x: hotspot.x * scale, y: hotspot.y * scale))
    }
}
