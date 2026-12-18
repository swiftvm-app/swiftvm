import CoreGraphics
import IOSurface

/// Owned by the RFB reader or the SPICE context. A slot can skip many frames while a
/// viewer uses it. Its next write must include every change since its last one.
final class DisplayPool {
    let bounds: CGRect
    let format: OSType
    private var slots: [(surface: IOSurface, damage: CGRect)] = []
    private var next = 0

    init?(width: Int, height: Int, format: OSType) {
        bounds = CGRect(x: 0, y: 0, width: width, height: height)
        self.format = format
        let properties: [IOSurfacePropertyKey: any Sendable] = [
            .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: format,
        ]
        for _ in 0..<3 {
            guard let surface = IOSurface(properties: properties) else { return nil }
            slots.append((surface, bounds))
        }
    }

    func record(_ damage: CGRect) {
        let clipped = damage.intersection(bounds)
        guard !clipped.isEmpty else { return }
        for index in slots.indices {
            slots[index].damage = slots[index].damage.union(clipped)
        }
    }

    func take() -> (surface: IOSurface, damage: CGRect)? {
        for offset in slots.indices {
            let index = (next + offset) % slots.count
            let slot = slots[index]
            guard !slot.surface.isInUse else { continue }
            slots[index].damage = .null
            next = (index + 1) % slots.count
            return slot
        }
        return nil
    }
}
