import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

func readStreetPixels(_ renderer: StreetRenderer, device: any MTLDevice, scene: SceneSnapshot,
                      elapsed: Float? = nil, toneMap: ToneMapPass? = nil, usePlan: Bool = false,
                      linearHDR: Bool = false) throws -> Data {
    // The planned readback and tone map both require an SDR destination.
    precondition(!linearHDR || (toneMap == nil && !usePlan))
    let size = 256, rowBytes = size * (linearHDR ? 8 : 4)
    let format: MTLPixelFormat = linearHDR ? ToneMapPass.sceneFormat : .bgra8Unorm_srgb
    let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                                                                    width: size, height: size, mipmapped: false)
    colorDescriptor.usage = .renderTarget; colorDescriptor.storageMode = .private
    let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                    width: size, height: size, mipmapped: false)
    depthDescriptor.usage = .renderTarget; depthDescriptor.storageMode = .private
    let color = try XCTUnwrap(device.makeTexture(descriptor: colorDescriptor))
    let radiance: (any MTLTexture)?
    if toneMap != nil {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.sceneFormat,
                                                                   width: size, height: size, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        radiance = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    } else {
        radiance = nil
    }
    let depth = try XCTUnwrap(device.makeTexture(descriptor: depthDescriptor))
    let readback = try XCTUnwrap(device.makeBuffer(length: rowBytes * size, options: .storageModeShared))
    let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
    let bindings: StreetOffscreenBindings?
    if usePlan {
        let plan = try XCTUnwrap(OffscreenFramePlan(width: size, height: size, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 2 * 1024 * 1024, hdr: toneMap != nil))
        bindings = try StreetOffscreenBindings(plan: plan, device: device, output: color, depth: depth,
                                               radiance: radiance, readback: readback)
    } else {
        bindings = nil
    }
    let pass = bindings?.makeScenePass() ?? MTLRenderPassDescriptor()
    if bindings == nil {
        pass.colorAttachments[0].texture = radiance ?? color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
    }
    func encodeScene() {
        XCTAssertTrue(renderer.encode(scene: scene, aspect: 1, pass: pass, command: command, elapsed: elapsed))
    }
    func resolve() throws {
        XCTAssertTrue(try XCTUnwrap(toneMap).encode(source: XCTUnwrap(radiance), output: color, command: command))
    }
    func copyOutput() throws {
        if let bindings {
            try bindings.encodeReadback(command)
            return
        }
        let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
        blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: size, height: size, depth: 1), to: readback,
                  destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * size)
        blit.endEncoding()
    }
    if usePlan {
        let plan = try StreetFramePass.plan(hdr: toneMap != nil, readback: true)
        for step in plan.orderedPasses {
            switch step {
            case .scene: encodeScene()
            case .toneMap: try resolve()
            case .readback: try copyOutput()
            }
        }
    } else {
        encodeScene()
        if toneMap != nil { try resolve() }
        try copyOutput()
    }
    command.commit()
    command.waitUntilCompleted()
    XCTAssertEqual(command.status, .completed)
    return Data(bytes: readback.contents(), count: rowBytes * size)
}
