import GuestChannel
import GuestDisplayBridge
import IOSurface
import Metal

/// The SPICE context serializes canvas updates, GL draws and GPU completions. A GL
/// draw owns its destination until completion, independently of any viewer's release.
final class SpiceFrames: NSObject, SVMGuestDisplaySink {
    private let frame: @Sendable (RFBClient.Picture, CGRect?) -> Void
    private let shape: @Sendable (GuestCursor?) -> Void
    private var pool: DisplayPool?
    private var source: (any MTLTexture)?
    private var visible = CGRect.zero
    private var textures: [IOSurfaceID: any MTLTexture] = [:]
    private var writing: [ObjectIdentifier: RFBClient.Picture] = [:]
    private var changes = CGRect.null

    init(frame: @escaping @Sendable (RFBClient.Picture, CGRect?) -> Void, cursor: @escaping @Sendable (GuestCursor?) -> Void) {
        self.frame = frame
        self.shape = cursor
    }

    private func reserve(size: CGSize, format: OSType, damage: CGRect) -> (RFBClient.Picture, CGRect)? {
        guard (1...16384).contains(size.width), (1...16384).contains(size.height) else { return nil }
        if pool?.bounds.size != size || pool?.format != format {
            textures.removeAll()
            pool = DisplayPool(width: Int(size.width), height: Int(size.height), format: format)
            changes = CGRect(origin: .zero, size: size)
        }
        guard let pool else { return nil }
        let dirty = damage.isNull ? pool.bounds : damage.intersection(pool.bounds)
        guard !dirty.isEmpty else { return nil }
        pool.record(dirty)
        changes = changes.union(dirty)
        guard let slot = pool.take(replacingHeld: true) else { return nil }
        if let replaced = slot.replaced { textures[replaced] = nil }
        let picture = RFBClient.Picture(surface: slot.surface, width: slot.surface.width, height: slot.surface.height)
        return (picture, slot.damage)
    }

    private func publish(_ picture: RFBClient.Picture) {
        frame(picture, changes == pool?.bounds ? nil : changes)
        changes = .null
    }

    func destination(for source: any MTLTexture, visible: CGRect, damage: UnsafeMutablePointer<CGRect>) -> (any MTLTexture)? {
        // Even a same-size scanout can have entirely different contents.
        if self.source !== source || self.visible != visible {
            self.source = source
            self.visible = visible
            damage.pointee = .null
        }
        let format: OSType = source.pixelFormat == .rgba8Unorm ? 0x5247_4241 : RFBClient.pixelFormat
        guard let (picture, copy) = reserve(size: visible.size, format: format, damage: damage.pointee) else { return nil }
        damage.pointee = copy
        let id = picture.surface.surfaceID
        if textures[id] == nil {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: source.pixelFormat, width: picture.width, height: picture.height, mipmapped: false
            )
            descriptor.storageMode = .shared
            descriptor.usage = .shaderRead
            textures[id] = source.device.makeTexture(descriptor: descriptor, iosurface: picture.surface, plane: 0)
        }
        guard let texture = textures[id] else {
            pool = nil
            return nil
        }
        writing[ObjectIdentifier(texture)] = picture
        return texture
    }

    func finished(_ destination: any MTLTexture, success: Bool) {
        guard let picture = writing.removeValue(forKey: ObjectIdentifier(destination)) else { return }
        guard success else {
            if let pool {
                pool.record(pool.bounds)
                changes = pool.bounds
            }
            return
        }
        publish(picture)
    }

    func canvas(_ pixels: UnsafeRawPointer, width: Int, height: Int, stride: Int, rgb555: Bool, damage: CGRect) {
        let bytes = rgb555 ? 2 : 4
        guard (1...16384).contains(width), (1...16384).contains(height), stride >= width * bytes else { return }
        let redraw = source == nil ? damage : .null
        source = nil
        guard let (picture, rect) = reserve(size: CGSize(width: width, height: height), format: RFBClient.pixelFormat, damage: redraw)
        else { return }
        let surface = picture.surface
        guard surface.lock(options: [], seed: nil) == 0 else {
            pool = nil
            return
        }
        let x = Int(rect.minX)
        for y in Int(rect.minY)..<Int(rect.maxY) {
            let from = pixels + y * stride + x * bytes
            let to = surface.baseAddress + y * surface.bytesPerRow + x * 4
            if rgb555 {
                for column in 0..<Int(rect.width) {
                    let color = UInt32(from.loadUnaligned(fromByteOffset: column * 2, as: UInt16.self))
                    // Replicate the top three bits of each five-bit channel into the low bits.
                    let rgb = (color & 0x001f) << 3 | (color & 0x03e0) << 6 | (color & 0x7c00) << 9
                    to.storeBytes(of: rgb | (rgb >> 5 & 0x070707) | 0xFF000000, toByteOffset: column * 4, as: UInt32.self)
                }
            } else {
                to.copyMemory(from: from, byteCount: Int(rect.width) * 4)
            }
        }
        surface.unlock(options: [], seed: nil)
        publish(picture)
    }

    func cursor(_ pixels: UnsafeRawPointer?, size: CGSize, hotspot: CGPoint, inverted: Bool) {
        let width = Int(size.width), height = Int(size.height)
        guard let pixels, (1...1024).contains(width), (1...1024).contains(height) else { shape(nil); return }
        var image = Data(bytes: pixels, count: width * height * 4)
        image.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for index in stride(from: 0, to: bytes.count, by: 4) {
                if inverted { bytes.swapAt(index, index + 2) }
                let alpha = UInt16(bytes[index + 3])
                for i in index...index + 2 { bytes[i] = UInt8(UInt16(bytes[i]) * alpha / 255) }
            }
        }
        shape(GuestCursor(width: width, height: height, hotspotX: Int(hotspot.x), hotspotY: Int(hotspot.y), pixels: image))
    }
}
