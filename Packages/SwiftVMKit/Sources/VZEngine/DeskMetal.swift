import AppKit
import CoreVideo
import IOSurface
import Metal
import VMCore

/// VZ presents an HDR display through a Metal layer. Mirror its contents without moving the
/// framework's layer out of its view or taking a drawable meant for the guest.
@MainActor
final class DeskMetal {
    let source: CAMetalLayer
    let size: CGSize
    private let queue: MTLCommandQueue
    private let mirror = CALayer()
    private let renderer: CARenderer
    private let descriptor: MTLTextureDescriptor
    private let properties: [IOSurfacePropertyKey: any Sendable]
    private typealias Target = (surface: IOSurface, texture: MTLTexture)
    private var targets: [Target]
    private var last: IOSurface?

    enum Output { case viewer, screenshot }

    init(source: CAMetalLayer, size: CGSize, output: Output) throws {
        self.source = source
        self.size = size
        let width = Int(size.width), height = Int(size.height)
        let hdr = output == .viewer
        let space = hdr ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB
        let format = hdr ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
        properties = [.width: width, .height: height, .bytesPerElement: hdr ? 8 : 4, .pixelFormat: format]
        descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: hdr ? .rgba16Float : .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        guard let queue = source.device?.makeCommandQueue(), let colorSpace = CGColorSpace(name: space),
              let surface = IOSurface(properties: properties),
              let texture = queue.device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
        else { throw MachineDeskError.unavailable }
        self.queue = queue
        targets = [(surface, texture)]
        renderer = CARenderer(mtlTexture: texture, options: [kCARendererMetalCommandQueue: queue, kCARendererColorSpace: colorSpace])
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mirror.frame = CGRect(origin: .zero, size: size)
        // Core Animation draws from the lower left. Both consumers count rows from the top.
        mirror.setAffineTransform(CGAffineTransform(scaleX: 1, y: -1))
        mirror.preferredDynamicRange = hdr ? .high : .standard
        mirror.contents = source.contents
        renderer.layer = mirror
        renderer.bounds = mirror.bounds
        CATransaction.commit()
        // A screenshot can be requested inside an implicit transaction, before the next run loop.
        CATransaction.flush()
    }

    /// Leave surfaces in flight with their readers. A slow viewer can skip frames, but
    /// can't make the producer allocate indefinitely or wait for a release.
    func render() async throws -> IOSurface? {
        guard let contents = source.contents else { return nil }
        if mirror.contents as AnyObject? !== contents as AnyObject {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            mirror.contents = contents
            CATransaction.commit()
        }
        // A viewer joining during a render can still be sent the last complete frame.
        let target: Target
        if let free = targets.first(where: { $0.surface !== last && !$0.surface.isInUse }) {
            target = free
        } else {
            guard targets.count < 3 else { return nil }
            guard let surface = IOSurface(properties: properties),
                  let texture = queue.device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
            else { throw MachineDeskError.unavailable }
            target = (surface, texture)
            targets.append(target)
        }
        renderer.setDestination(target.texture)
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        guard !renderer.updateBounds().isEmpty else { renderer.endFrame(); return nil }
        // The destination may have last held a different frame.
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        // CARenderer submits on this queue. Signal readers only after the preceding work.
        guard let fence = queue.makeCommandBuffer() else { throw MachineDeskError.unavailable }
        fence.commit()
        await fence.completed()
        guard fence.status == .completed else { throw fence.error ?? MachineDeskError.unavailable }
        last = target.surface
        return target.surface
    }
}
