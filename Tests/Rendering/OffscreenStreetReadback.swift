import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

func readStreetPixels(_ renderer: StreetRenderer, device: any MTLDevice, scene: SceneSnapshot,
                           elapsed: Float? = nil) throws -> Data {
    let size = 256, rowBytes = size * 4
    let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                    width: size, height: size, mipmapped: false)
    colorDescriptor.usage = .renderTarget; colorDescriptor.storageMode = .private
    let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                    width: size, height: size, mipmapped: false)
    depthDescriptor.usage = .renderTarget; depthDescriptor.storageMode = .private
    let color = try XCTUnwrap(device.makeTexture(descriptor: colorDescriptor))
    let depth = try XCTUnwrap(device.makeTexture(descriptor: depthDescriptor))
    let readback = try XCTUnwrap(device.makeBuffer(length: rowBytes * size, options: .storageModeShared))
    let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = color
    pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = StreetRenderer.sky
    pass.depthAttachment.texture = depth
    pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
    pass.depthAttachment.clearDepth = 1
    XCTAssertTrue(renderer.encode(scene: scene, aspect: 1, pass: pass, command: command, elapsed: elapsed))
    let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
    blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
              sourceSize: .init(width: size, height: size, depth: 1), to: readback,
              destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * size)
    blit.endEncoding(); command.commit(); command.waitUntilCompleted()
    XCTAssertEqual(command.status, .completed)
    return Data(bytes: readback.contents(), count: rowBytes * size)
}
