import IOSurface
import Metal
import SwiftVMProtocol
import Testing
import XPC
@testable import SwiftVM

@MainActor
@Suite struct DisplaySurfaceTests {
    @Test func theSurfaceAndItsDeclarationMustAgree() throws {
        let message = xpc_dictionary_create_empty()
        xpc_dictionary_set_int64(message, DisplayMessage.width, 16)
        xpc_dictionary_set_int64(message, DisplayMessage.height, 16)

        func declare(_ code: UInt32, bytes: Int, as name: String) throws -> DisplaySurface? {
            let surface = try #require(IOSurface(properties: [
                .width: 16, .height: 16, .pixelFormat: code, .bytesPerElement: bytes,
            ]))
            xpc_dictionary_set_value(message, DisplayMessage.surface, IOSurfaceCreateXPCObject(surface))
            xpc_dictionary_set_string(message, DisplayMessage.format, name)
            return DisplaySurface(message)
        }

        #expect(try declare(0x4247_5241, bytes: 4, as: "bgra8")?.format == .bgra8Unorm)
        #expect(try declare(0x5247_4241, bytes: 4, as: "rgba8")?.format == .rgba8Unorm)
        #expect(try declare(0x5247_6841, bytes: 8, as: "rgba16Float")?.format == .rgba16Float)
        #expect(try declare(0x5247_6841, bytes: 8, as: "bgra8") == nil)
        #expect(try declare(0x5247_6841, bytes: 4, as: "rgba16Float") == nil)
        #expect(try declare(0x4247_5241, bytes: 4, as: "rgba16Float") == nil)
    }
}
