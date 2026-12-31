import CoreGraphics
import Foundation
import ImageIO
import IOSurface
import QuartzCore
import Testing
import VMCore
@testable import VZEngine

@Suite struct MachineDeskTests {
    @Test @MainActor func theDisplayCanSwitchFromABootSurfaceToAMetalLayer() throws {
        let root = CALayer()
        let boot = CALayer()
        let surface = try #require(IOSurface(properties: [.width: 16, .height: 16, .bytesPerElement: 4]))
        boot.contents = surface
        root.addSublayer(boot)
        guard case .surface(let found) = MachineDesk.picture(in: root) else {
            Issue.record("The boot surface was missed.")
            return
        }
        #expect(found.surfaceID == surface.surfaceID)

        let display = CAMetalLayer()
        root.replaceSublayer(boot, with: display)
        guard case .metal(let layer) = MachineDesk.picture(in: root) else {
            Issue.record("The display was mistaken for a sleeping guest.")
            return
        }
        #expect(layer === display)
        display.removeFromSuperlayer()
        #expect(MachineDesk.picture(in: root) == nil)
    }

    @Test func aPictureOfTheDisplayKeepsItsColors() throws {
        // Two pixels as a display's surface has them: blue first, then green, red, and a byte that
        // says nothing. A red one and a blue one, in a row that is longer than its pixels.
        let frame = ScreenFrame(width: 2, height: 1, bytesPerRow: 12, pixels: Data([0, 0, 255, 0, 255, 0, 0, 0, 9, 9, 9, 9]))
        let png = try #require(frame.png())

        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 2 && image.height == 1)
        var pixels = [UInt8](repeating: 0, count: 8)
        let context = try #require(CGContext(
            data: &pixels, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 1))
        #expect(Array(pixels[0..<3]) == [255, 0, 0])
        #expect(Array(pixels[4..<7]) == [0, 0, 255])
    }
}
