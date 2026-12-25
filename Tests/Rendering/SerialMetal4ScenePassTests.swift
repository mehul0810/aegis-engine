import AegisMetal
import Metal
import XCTest

final class SerialMetal4ScenePassTests: XCTestCase {
    func testSchedulerStopAdmissionDrainsWithoutRecyclingActiveSlots() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else { throw XCTSkip("Metal 4 unavailable") }
        let scheduler = try Metal4FrameScheduler(device: device)
        var idle: Metal4Frame? = try scheduler.begin()
        XCTAssertNotNil(idle)
        idle = nil
        XCTAssertEqual(scheduler.status.cachedSlots, 1)
        var active: Metal4Frame? = try scheduler.begin()
        XCTAssertNotNil(active)
        scheduler.stopAdmission()
        XCTAssertFalse(scheduler.status.accepting)
        XCTAssertFalse(scheduler.status.failed)
        XCTAssertFalse(scheduler.status.isDrained)
        XCTAssertEqual(scheduler.status.inFlight, 1)
        XCTAssertThrowsError(try scheduler.begin())
        active = nil
        XCTAssertTrue(scheduler.status.isDrained)
        XCTAssertEqual(scheduler.status.cachedSlots, 0)
        scheduler.stopAdmission()
        XCTAssertTrue(scheduler.status.isDrained)
    }

    func testVertexBindingsAndIndexedDepthReadback() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else { throw XCTSkip("Metal 4 unavailable") }
        let pass = try SerialMetal4ScenePass(device: device)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: 64, height: 64, mipmapped: false)
        desc.storageMode = .private
        desc.usage = [.renderTarget, .shaderRead]
        let depth = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let library = try device.makeLibrary(source: """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 plane(uint id [[vertex_id]], device const float2 *p [[buffer(0)]],
                            constant float& depth [[buffer(1)]]) {
            return float4(p[id], depth, 1);
        }
        """, options: nil)
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.vertexFunction = try XCTUnwrap(library.makeFunction(name: "plane"))
        pipeline.depthAttachmentPixelFormat = .depth32Float
        let state = try device.makeRenderPipelineState(descriptor: pipeline)
        let descDepth = MTLDepthStencilDescriptor()
        descDepth.depthCompareFunction = .less
        descDepth.isDepthWriteEnabled = true
        let depthState = try XCTUnwrap(device.makeDepthStencilState(descriptor: descDepth))
        let vertices: [SIMD2<Float>] = [[-1,-1],[3,-1],[-1,3]]
        let indices: [UInt16] = [0,1,2]
        let v = try XCTUnwrap(device.makeBuffer(bytes: vertices, length: 24, options: .storageModeShared))
        let i = try XCTUnwrap(device.makeBuffer(bytes: indices, length: 6, options: .storageModeShared))
        XCTAssertThrowsError(try pass.render(depth: depth, pipeline: state) { enc in
            enc.setVertexBuffer(v, offset: v.length, index: 0)
        })
        try pass.render(depth: depth, pipeline: state) { enc in
            enc.setVertexBuffer(v, offset: 0, index: 0)
            enc.setDepthStencilState(depthState)
            var z: Float = 0.25
            enc.setVertexBytes(&z, length: 4, index: 1)
            enc.drawIndexedPrimitives(type: .triangle, indexCount: 3, indexType: .uint16, indexBuffer: i, indexBufferOffset: 0)
            z = 0.75
            enc.setVertexBytes(&z, length: 4, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        let readback = try XCTUnwrap(device.makeBuffer(length: 256 * 64, options: .storageModeShared))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(cmd.makeBlitCommandEncoder())
        blit.copy(from: depth, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: 64, height: 64, depth: 1), to: readback,
                  destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256 * 64)
        blit.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed)
        XCTAssertEqual(readback.contents().assumingMemoryBound(to: Float.self)[32 * 64 + 32], 0.25)
    }
}

extension SerialMetal4ScenePassTests {
    func testHDRScissorAndIndirectTextureReadback() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else { throw XCTSkip("Metal 4 unavailable") }
        let pass = try SerialMetal4ScenePass(device: device)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 64, height: 64, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.renderTarget, .shaderRead]
        let color = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let input = try XCTUnwrap(device.makeTexture(descriptor: desc))
        var pixel: SIMD4<Float16> = [2,0.5,0.25,1]
        input.replace(region: MTLRegionMake2D(0,0,1,1), mipmapLevel: 0, withBytes: &pixel, bytesPerRow: 8)
        desc.pixelFormat = .depth32Float
        desc.storageMode = .private
        let depth = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let library = try device.makeLibrary(source: """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 tri(uint id [[vertex_id]]) {
            return float4(id == 1 ? 3.f : -1.f, id == 2 ? 3.f : -1.f, 0.5f, 1.f);
        }
        fragment half4 shade(texture2d<half, access::read> image [[texture(21)]],
                             constant float &gain [[buffer(1)]]) {
            return image.read(uint2(0)) * half(gain);
        }
        """, options: nil)
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.vertexFunction = try XCTUnwrap(library.makeFunction(name: "tri"))
        pipeline.fragmentFunction = try XCTUnwrap(library.makeFunction(name: "shade"))
        pipeline.depthAttachmentPixelFormat = .depth32Float
        pipeline.colorAttachments[0].pixelFormat = .rgba16Float
        let state = try device.makeRenderPipelineState(descriptor: pipeline)
        var args: SIMD4<UInt32> = [3,1,0,0]
        let indirect = try XCTUnwrap(device.makeBuffer(bytes: &args, length: 16, options: .storageModeShared))
        try pass.render(color: color, depth: depth, scissor: MTLScissorRect(x: 0, y: 0, width: 32, height: 64)) { enc in
            enc.setRenderPipelineState(state)
            var gain: Float = 2
            enc.setFragmentBytes(&gain, length: 4, index: 1)
            enc.setFragmentTexture(input, index: 21)
            enc.drawPrimitives(type: .triangle, indirectBuffer: indirect, indirectBufferOffset: 0)
        }
        color.getBytes(&pixel, bytesPerRow: 8, from: MTLRegionMake2D(8,8,1,1), mipmapLevel: 0)
        XCTAssertEqual(pixel, [4,1,0.5,2])
        color.getBytes(&pixel, bytesPerRow: 8, from: MTLRegionMake2D(40,8,1,1), mipmapLevel: 0)
        XCTAssertEqual(pixel, [0,0,0,1])
    }
}

extension SerialMetal4ScenePassTests {
    func testScheduledDepthAndBoundedAdmission() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else { throw XCTSkip("Metal 4 unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        XCTAssertThrowsError(try Metal4FrameScheduler(device: device, maximumFrames: 3))
        let scheduler = try Metal4FrameScheduler(device: device)
        let frame = try scheduler.begin()
        var second: Metal4Frame? = try scheduler.begin()
        let rejected = expectation(description: "unfinished output cannot present")
        second?.notify(on: .global()) { ok in
            XCTAssertFalse(ok)
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 2)
        XCTAssertThrowsError(try scheduler.begin())
        second = nil
        XCTAssertEqual(scheduler.inFlight, 1)

        let producer = try XCTUnwrap(queue.makeCommandBuffer())
        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        try frame.prepare(producer)
        producer.encodeWaitForEvent(gate, value: 1)
        try frame.submit(producer)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
            width: 64, height: 64, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        let depth = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let library = try device.makeLibrary(source: """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 point() { return float4(0,0,0,1); }
        """, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "point")
        desc.depthAttachmentPixelFormat = .depth32Float
        let pipeline = try device.makeRenderPipelineState(descriptor: desc)
        try frame.scenePass().render(depth: depth, pipeline: pipeline) { _ in }
        let output = try XCTUnwrap(queue.makeCommandBuffer())
        try frame.prepare(output)
        XCTAssertThrowsError(try frame.prepare(output))
        let buffer = try XCTUnwrap(device.makeBuffer(length: 256 * 64, options: .storageModeShared))
        let blit = try XCTUnwrap(output.makeBlitCommandEncoder())
        blit.copy(from: depth, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0,y: 0,z: 0),
                  sourceSize: .init(width: 64,height: 64,depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: 256, destinationBytesPerImage: 256 * 64)
        blit.endEncoding()
        try frame.finish(output)
        output.commit()
        XCTAssertFalse(frame.waitForCompletion(timeout: .now()))
        XCTAssertThrowsError(try frame.scenePass())
        gate.signaledValue = 1
        XCTAssertTrue(frame.waitForCompletion(timeout: .now() + 5))
        XCTAssertEqual(buffer.contents().load(as: Float.self), 1)
        XCTAssertEqual(scheduler.inFlight, 0)
        XCTAssertFalse(scheduler.failed)
    }
}

extension SerialMetal4ScenePassTests {
    func testAbandonedOutputRetiresScheduler() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else { throw XCTSkip("Metal 4 unavailable") }
        let scheduler = try Metal4FrameScheduler(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let frame = try scheduler.begin()
        try autoreleasepool {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            try frame.prepare(command)
            try frame.finish(command)
        }
        XCTAssertFalse(frame.waitForCompletion(timeout: .now() + 2))
        XCTAssertTrue(scheduler.failed)
        XCTAssertEqual(scheduler.inFlight, 0)
        XCTAssertThrowsError(try scheduler.begin())
    }
}

extension SerialMetal4ScenePassTests {
    func testStorageReuseWaitsForFinalOutputAndRejectsStaleEncoder() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else { throw XCTSkip("Metal 4 unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let scheduler = try Metal4FrameScheduler(device: device, maximumFrames: 1)
        let texture = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
            width: 64, height: 64, mipmapped: false)
        texture.storageMode = .private
        texture.usage = .renderTarget
        let depth = try XCTUnwrap(device.makeTexture(descriptor: texture))
        texture.pixelFormat = .rgba16Float
        texture.storageMode = .shared
        let color = try XCTUnwrap(device.makeTexture(descriptor: texture))
        let library = try device.makeLibrary(source: """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 tri(uint id [[vertex_id]]) {
            return float4(id == 1 ? 3.f : -1.f, id == 2 ? 3.f : -1.f, 0.5f, 1.f);
        }
        fragment half4 shade(constant float &gain [[buffer(0)]]) { return half4(gain); }
        """, options: nil)
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.vertexFunction = try XCTUnwrap(library.makeFunction(name: "tri"))
        pipeline.depthAttachmentPixelFormat = .depth32Float
        let shadow = try device.makeRenderPipelineState(descriptor: pipeline)
        pipeline.colorAttachments[0].pixelFormat = .rgba16Float
        pipeline.fragmentFunction = try XCTUnwrap(library.makeFunction(name: "shade"))
        let hdr = try device.makeRenderPipelineState(descriptor: pipeline)
        var stale: SerialMetal4ScenePass?
        for i in 0..<3 {
            let frame = try scheduler.begin()
            let pass = try frame.scenePass()
            if let stale {
                XCTAssertThrowsError(try stale.render(depth: depth, pipeline: shadow) { _ in XCTFail() })
            }
            try pass.render(depth: depth, pipeline: shadow) { encoder in
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            var gain = Float(i + 1)
            try pass.render(color: color, depth: depth) { encoder in
                encoder.setRenderPipelineState(hdr)
                encoder.setFragmentBytes(&gain, length: 4, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            XCTAssertEqual(frame.reusedAllocators, i == 0 ? 0 : 2)
            XCTAssertEqual(frame.reusedConstants, i == 0 ? 0 : 2)
            let output = try XCTUnwrap(queue.makeCommandBuffer())
            let gate = try XCTUnwrap(device.makeSharedEvent())
            defer { gate.signaledValue = 1 }
            try frame.prepare(output)
            output.encodeWaitForEvent(gate, value: 1)
            try frame.finish(output)
            output.commit()
            XCTAssertThrowsError(try scheduler.begin())
            gate.signaledValue = 1
            XCTAssertTrue(frame.waitForCompletion(timeout: .now() + 5))
            var pixel = SIMD4<Float16>.zero
            color.getBytes(&pixel, bytesPerRow: 8, from: MTLRegionMake2D(8,8,1,1), mipmapLevel: 0)
            XCTAssertEqual(pixel, SIMD4(repeating: Float16(gain)))
            stale = pass
        }
    }
}
