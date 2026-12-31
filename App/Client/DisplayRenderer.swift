import AppKit
import IOSurface
import Metal
import SwiftVMProtocol
import XPC

/// The slot number belongs to one XPC connection. Only the object sent with it grants access.
struct DisplaySurface {
    private typealias Key = DisplayMessage
    let surface: IOSurface
    let format: MTLPixelFormat
    let visible: CGRect
    let bottomUp: Bool
    let alpha: UInt32

    init?(_ message: xpc_object_t) {
        guard let object = xpc_dictionary_get_value(message, Key.surface),
              let surface = IOSurfaceLookupFromXPCObject(object) as IOSurface?,
              surface.width == xpc_dictionary_get_int64(message, Key.width),
              surface.height == xpc_dictionary_get_int64(message, Key.height),
              let layout = DisplayPixelFormat(pixelFormat: surface.pixelFormat, bytesPerElement: surface.bytesPerElement),
              Key.string(message, Key.format) == layout.rawValue else { return nil }
        self.surface = surface
        switch layout {
        case .bgra8: format = .bgra8Unorm
        case .rgba8: format = .rgba8Unorm
        case .rgba16Float: format = .rgba16Float
        }
        let bounds = CGRect(x: 0, y: 0, width: surface.width, height: surface.height)
        visible = xpc_dictionary_get_dictionary(message, Key.visibleRect).map(Key.rect) ?? bounds
        guard !visible.isEmpty, bounds.contains(visible), visible.integral == visible else { return nil }
        bottomUp = Key.string(message, Key.orientation) == "bottomUp"
        switch Key.string(message, Key.alpha) {
        case "premultiplied": alpha = 1
        case "backdropKey": alpha = 2
        default: alpha = 0
        }
    }
}

/// One queue orders the reads of the shared surface and the copies to all the windows.
/// The private picture remains safe to crop or redisplay after the daemon reuses its slot.
final class DisplayRenderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let hdrPipeline: MTLRenderPipelineState
    var outputFormat: MTLPixelFormat? { picture?.pixelFormat }
    private var picture: MTLTexture?

    @concurrent static func make() async throws -> DisplayRenderer {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw CocoaError(.featureUnsupported)
        }
        let library = try await device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;

            vertex float4 screen(uint id [[vertex_id]]) {
                return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
            }

            fragment half4 display(float4 position [[position]], texture2d<half, access::read> pixels [[texture(0)]],
                                   constant uint4 &source [[buffer(0)]]) {
                uint2 p = uint2(position.xy) + source.xy;
                if (source.z) p.y = pixels.get_height() - 1 - p.y;
                half4 color = pixels.read(p);
                if (source.w == 1) return color;
                if (source.w == 2 && all(color.rgb == half3(1, 0, 1))) return half4(0);
                return half4(color.rgb, 1);
            }
            """, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "screen")
        descriptor.fragmentFunction = library.makeFunction(name: "display")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipeline = try await device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.colorAttachments[0].pixelFormat = .rgba16Float
        let hdrPipeline = try await device.makeRenderPipelineState(descriptor: descriptor)
        return await DisplayRenderer(device: device, queue: queue, pipeline: pipeline, hdrPipeline: hdrPipeline)
    }

    private init(device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState, hdrPipeline: MTLRenderPipelineState) {
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.hdrPipeline = hdrPipeline
    }

    func draw(_ frame: DisplaySurface, completion: @escaping @MainActor (Bool) -> Void) {
        let surface = frame.surface
        let input = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: frame.format, width: surface.width, height: surface.height, mipmapped: false
        )
        input.storageMode = .shared
        input.usage = .shaderRead
        let width = Int(frame.visible.width), height = Int(frame.visible.height)
        let target: MTLPixelFormat = frame.format == .rgba16Float ? .rgba16Float : .bgra8Unorm
        if picture?.width != width || picture?.height != height || outputFormat != target {
            let output = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: target, width: width, height: height, mipmapped: false)
            output.storageMode = .private
            output.usage = .renderTarget
            picture = device.makeTexture(descriptor: output)
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = picture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard picture != nil, let texture = device.makeTexture(descriptor: input, iosurface: surface, plane: 0),
              let command = queue.makeCommandBuffer(), let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else { completion(false); return }
        var source = SIMD4(UInt32(frame.visible.minX), UInt32(frame.visible.minY), frame.bottomUp ? 1 : 0, frame.alpha)
        encoder.setRenderPipelineState(target == .rgba16Float ? hdrPipeline : pipeline)
        encoder.setFragmentBytes(&source, length: MemoryLayout.size(ofValue: source), index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        // The connection can close while the GPU is still reading the producer's picture.
        surface.incrementUseCount()
        command.addCompletedHandler { buffer in
            surface.decrementUseCount()
            let success = buffer.status == .completed
            DispatchQueue.main.async { completion(success) }
        }
        command.commit()
    }

    func present(_ region: CGRect, on drawable: CAMetalDrawable) {
        guard let picture, drawable.texture.pixelFormat == picture.pixelFormat,
              drawable.texture.width == Int(region.width), drawable.texture.height == Int(region.height),
              CGRect(x: 0, y: 0, width: picture.width, height: picture.height).contains(region),
              let command = queue.makeCommandBuffer(), let encoder = command.makeBlitCommandEncoder() else { return }
        encoder.copy(
            from: picture, sourceSlice: 0, sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: Int(region.minX), y: Int(region.minY), z: 0),
            sourceSize: MTLSize(width: Int(region.width), height: Int(region.height), depth: 1),
            to: drawable.texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin()
        )
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }
}
