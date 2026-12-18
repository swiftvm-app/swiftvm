import CoreGraphics
import IOSurface

/// Owned by the RFB reader or the SPICE context. A slot can skip many frames while a
/// viewer uses it. Its next write must include every change since its last one.
final class DisplayPool {
    let bounds: CGRect
    let format: OSType
    private let properties: [IOSurfacePropertyKey: any Sendable]
    private var slots: [(surface: IOSurface, damage: CGRect)] = []
    private var next = 0

    init?(width: Int, height: Int, format: OSType) {
        bounds = CGRect(x: 0, y: 0, width: width, height: height)
        self.format = format
        properties = [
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

    func take(replacingHeld: Bool = false) -> (surface: IOSurface, damage: CGRect, replaced: IOSurfaceID?)? {
        for offset in slots.indices {
            let index = (next + offset) % slots.count
            let slot = slots[index]
            guard !slot.surface.isInUse else { continue }
            slots[index].damage = .null
            next = (index + 1) % slots.count
            return (slot.surface, slot.damage, nil)
        }
        // Viewers can hold different frames while a new one waits on the main queue.
        // Replace a slot only under pressure. Its old surface stays with its readers
        // until release or timeout, and the new surface needs a complete picture.
        guard replacingHeld, let surface = IOSurface(properties: properties) else { return nil }
        let replaced = slots[next].surface.surfaceID
        slots[next] = (surface, .null)
        next = (next + 1) % slots.count
        return (surface, bounds, replaced)
    }
}
