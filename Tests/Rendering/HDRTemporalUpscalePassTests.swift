import AegisMetal
import Metal
import MetalFX
import XCTest
import simd

final class HDRTemporalUpscalePassTests: XCTestCase {
    private struct DeformedVertex {
        var point: SIMD4<Float>
        var normal: SIMD4<Float>
        var texcoord: SIMD4<Float>
    }

    func testBudgetAndAspectBeforeDeviceSupport() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        XCTAssertThrowsError(try HDRTemporalUpscalePass(device: device, inputWidth: Int.max, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: .max)) {
            XCTAssertEqual($0 as? HDRTemporalUpscalePass.Failure, .invalidExtent)
        }
        XCTAssertThrowsError(try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 361,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: .max)) {
            XCTAssertEqual($0 as? HDRTemporalUpscalePass.Failure, .invalidExtent)
        }
        XCTAssertThrowsError(try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 1280 * 720 * 8 + 640 * 360 * 4 - 1)) {
            XCTAssertEqual($0 as? HDRTemporalUpscalePass.Failure, .budget)
        }
    }

    func testCameraMotionExcludesJitterAndResetsAfterInvalidFrame() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw XCTSkip("Temporal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let pass = try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 9 << 20)
        func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 640, height: 360,
                                                                mipmapped: false)
            info.storageMode = .private
            info.usage = [.renderTarget, usage]
            return try XCTUnwrap(device.makeTexture(descriptor: info))
        }
        let color = try texture(.rgba16Float, pass.requiredInputUsage)
        let depth = try texture(.depth32Float, pass.requiredDepthUsage)
        let pixels = try XCTUnwrap(device.makeBuffer(length: 512, options: .storageModeShared))
        let points: [SIMD4<Float>] = [[-0.8,-0.8,0.5,1], [0.8,-0.8,0.5,1], [0,0.8,0.5,1]]
        let vertices = try XCTUnwrap(device.makeBuffer(bytes:points, length:48, options:.storageModeShared))
        let deformedPoints = points.map { point in
            DeformedVertex(point: point, normal: [0, 1, 0, 0], texcoord: .zero)
        }
        let previousPoints = points.map { point in
            DeformedVertex(point: point + SIMD4<Float>(0.025, 0, 0, 0),
                           normal: [0, 1, 0, 0], texcoord: .zero)
        }
        let deformedStride = MemoryLayout<DeformedVertex>.stride
        let deformedVertices = try XCTUnwrap(device.makeBuffer(bytes: deformedPoints,
            length: deformedPoints.count * deformedStride, options: .storageModeShared))
        let previousVertices = try XCTUnwrap(device.makeBuffer(bytes: previousPoints,
            length: previousPoints.count * deformedStride, options: .storageModeShared))
        let shortPreviousVertices = try XCTUnwrap(device.makeBuffer(length: 32, options: .storageModeShared))
        let order: [UInt16] = [400,0,1,2]
        let indices = try XCTUnwrap(device.makeBuffer(bytes:order, length:8, options:.storageModeShared))
        let identity = matrix_identity_float4x4
        XCTAssertNil(HDRTemporalUpscalePass.RigidDraw(vertices:vertices,vertexCount:3,stride:16,
            currentModel:identity,previousModel:identity,indices:indices,indexOffset:4,indexCount:3))
        XCTAssertNil(HDRTemporalUpscalePass.RigidDraw(vertices:vertices,vertexCount:6,stride:16,
            currentModel:identity,previousModel:identity))
        XCTAssertNil(HDRTemporalUpscalePass.RigidDraw(vertices:vertices,vertexCount:3,stride:16,
            currentModel:identity,previousModel:identity,previousVertices:shortPreviousVertices))
        for frame in 0..<10 {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let desc = MTLRenderPassDescriptor()
            desc.colorAttachments[0].texture = color
            desc.colorAttachments[0].loadAction = .clear
            desc.colorAttachments[0].clearColor = MTLClearColorMake(2, 0.5, 0.25, 1)
            desc.colorAttachments[0].storeAction = .store
            desc.depthAttachment.texture = depth
            desc.depthAttachment.loadAction = .clear
            desc.depthAttachment.clearDepth = 0.5
            desc.depthAttachment.storeAction = .store
            try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: desc)).endEncoding()
            var vp = matrix_identity_float4x4
            vp.columns.3.x = Float(frame) * (2 / 320)
            vp.columns.3.y = Float(frame) * (1 / 180)
            if frame == 2 {
                XCTAssertNil(pass.encode(source: color, depth: depth, viewProjection: vp,
                                         reset: false, jitter: [.nan, 0], command: command))
            }
            let jitter: SIMD2<Float> = frame.isMultiple(of: 2) ? [0.25, -0.25] : [-0.25, 0.25]
            var current = identity
            current.columns.3.x = 5.0 / 320
            if frame == 6 { current.columns.3.z = 0.2 }
            var prior = identity
            if frame == 7 { prior.columns.3.z = -1 }
            if frame == 8 { prior.columns.3.z = 1 }
            let indexed = frame == 5
            let usesDeformedHistory = frame == 5
            let rigid = try XCTUnwrap(HDRTemporalUpscalePass.RigidDraw(
                vertices: usesDeformedHistory ? deformedVertices : vertices, vertexCount: 3,
                stride: usesDeformedHistory ? deformedStride : 16,
                currentModel:current,previousModel:prior,indices:indexed ? indices : nil,
                indexOffset:indexed ? 2 : 0,indexCount:indexed ? 3 : 0,
                previousVertices: usesDeformedHistory ? previousVertices : nil))
            let output = try XCTUnwrap(pass.encode(source: color, depth: depth, viewProjection: vp,
                                                  reset: frame == 3, jitter: jitter,
                                                  rigidDraws: frame >= 3 ? [rigid] : [], command: command))
            XCTAssertEqual(pass.lastReset, frame == 0 || frame == 2 || frame == 3)
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            for (index, texture) in [pass.motion, output].enumerated() {
                blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: texture.width / 2, y: texture.height / 2, z: 0),
                          sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: pixels,
                          destinationOffset: index * 256, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
            }
            blit.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            func read(_ offset: Int) -> Float {
                Float(Float16(bitPattern: pixels.contents().load(fromByteOffset: offset, as: UInt16.self)))
            }
            // Frames 7 and 8 have no prior surface inside the depth range.
            if frame == 7 || frame == 8 {
                XCTAssertEqual(read(0), 640)
                XCTAssertEqual(read(2), 0)
            } else {
                let dx: Float = frame == 4 || frame == 9 ? -7 : (frame == 5 ? 1 : -2)
                XCTAssertEqual(read(0), pass.lastReset ? 0 : dx, accuracy: 0.01)
                XCTAssertEqual(read(2), pass.lastReset ? 0 : 1, accuracy: 0.01)
            }
            XCTAssertGreaterThan(read(256), 1)
        }
    }
}
