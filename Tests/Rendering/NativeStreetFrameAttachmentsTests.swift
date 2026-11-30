import AegisMetal
@testable import AegisPlatform
import Metal
import XCTest

final class NativeStreetFrameAttachmentsTests: XCTestCase {
    func testAttachmentSnapshotRejectsResizeMismatchAndUsesActualAspect() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        func texture(_ format: MTLPixelFormat, _ width: Int, _ height: Int) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                      height: height, mipmapped: false)
            descriptor.usage = .renderTarget
            return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }

        let oldColor = try texture(.bgra8Unorm_srgb, 64, 32)
        let oldDepth = try texture(StreetRenderer.depthFormat, 64, 32)
        let newColor = try texture(.bgra8Unorm_srgb, 96, 64)
        let newDepth = try texture(StreetRenderer.depthFormat, 96, 64)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].texture = oldColor
        pass.depthAttachment.texture = oldDepth
        XCTAssertEqual(NativeStreetFrameAttachments(pass: pass, drawableTexture: oldColor, device: device)?.aspect, 2)

        XCTAssertNil(NativeStreetFrameAttachments(pass: pass, drawableTexture: newColor, device: device))
        pass.colorAttachments[0].texture = newColor
        XCTAssertNil(NativeStreetFrameAttachments(pass: pass, drawableTexture: newColor, device: device))
        pass.depthAttachment.texture = newDepth
        pass.renderTargetWidth = oldColor.width
        XCTAssertNil(NativeStreetFrameAttachments(pass: pass, drawableTexture: newColor, device: device))
        pass.renderTargetWidth = newColor.width
        XCTAssertEqual(NativeStreetFrameAttachments(pass: pass, drawableTexture: newColor, device: device)?.aspect, 1.5)
        pass.colorAttachments[0].storeAction = .dontCare
        XCTAssertNil(NativeStreetFrameAttachments(pass: pass, drawableTexture: newColor, device: device))
    }
}
