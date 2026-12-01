import AegisMetal
import Metal
import XCTest

final class ScreenSpaceContactOcclusionPassTests: XCTestCase {
    func testPerspectiveConfigurationRejectsUnboundedAndInvalidInputs() {
        XCTAssertNil(ScreenSpaceContactOcclusionPass.Configuration(
            near: 0, far: 50, scale: [1, 1], radius: 0.4, maximumDistance: 16))
        XCTAssertNil(ScreenSpaceContactOcclusionPass.Configuration(
            near: 0.1, far: 50, scale: [.nan, 1], radius: 0.4, maximumDistance: 16))
        XCTAssertNil(ScreenSpaceContactOcclusionPass.Configuration(
            near: 0.1, far: 50, scale: [1, 1], radius: 8, maximumDistance: 16))
        XCTAssertNil(ScreenSpaceContactOcclusionPass.Configuration(
            near: 0.1, far: 50, scale: [1, 1], radius: 0.4, maximumDistance: 51))
    }

    func testDepthReadbackKeepsSkyAndFlatSurfacesOpenAndDarkensContact() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw XCTSkip("Requires a Metal device")
        }
        let pipeline = try ScreenSpaceContactOcclusionPass(device: device)
        let config = try XCTUnwrap(ScreenSpaceContactOcclusionPass.Configuration(
            near: 0.1, far: 50, scale: [1.2, 1.6], radius: 0.48, maximumDistance: 16))
        let width = 112, height = 80
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        depthDescriptor.storageMode = .private
        depthDescriptor.usage = [.renderTarget, .shaderRead]
        let depth = try XCTUnwrap(device.makeTexture(descriptor: depthDescriptor))
        let outputDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg16Float, width: width, height: height, mipmapped: false)
        outputDescriptor.storageMode = .shared
        outputDescriptor.usage = [.renderTarget, .shaderRead]
        let output = try XCTUnwrap(device.makeTexture(descriptor: outputDescriptor))
        outputDescriptor.width -= 1
        let wrongExtent = try XCTUnwrap(device.makeTexture(descriptor: outputDescriptor))
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertFalse(pipeline.encode(depth: depth, output: wrongExtent,
                                       configuration: config, command: command))

        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;
            vertex float4 depthFixture(uint id [[vertex_id]], constant float &d [[buffer(0)]]) {
                return float4(id == 1 ? 3. : -1., id == 2 ? 3. : -1., d, 1.);
            }
            """, options: nil)
        let depthPipelineDescriptor = MTLRenderPipelineDescriptor()
        depthPipelineDescriptor.vertexFunction = library.makeFunction(name: "depthFixture")
        depthPipelineDescriptor.depthAttachmentPixelFormat = .depth32Float
        let depthPipeline = try device.makeRenderPipelineState(descriptor: depthPipelineDescriptor)
        let depthStateDescriptor = MTLDepthStencilDescriptor()
        depthStateDescriptor.depthCompareFunction = .less
        depthStateDescriptor.isDepthWriteEnabled = true
        let pass = MTLRenderPassDescriptor()
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 1
        let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(depthPipeline)
        encoder.setDepthStencilState(try XCTUnwrap(device.makeDepthStencilState(descriptor: depthStateDescriptor)))
        func draw(_ rect: MTLScissorRect, viewDepth: Float) {
            var z = 50 / 49.9 - (0.1 * 50 / 49.9) / viewDepth
            encoder.setScissorRect(rect)
            encoder.setVertexBytes(&z, length: MemoryLayout<Float>.size, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        draw(MTLScissorRect(x: 8, y: 8, width: 96, height: 64), viewDepth: 3)
        draw(MTLScissorRect(x: 56, y: 22, width: 27, height: 37), viewDepth: 2.79)
        encoder.endEncoding()
        XCTAssertTrue(pipeline.encode(depth: depth, output: output, configuration: config, command: command))
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        XCTAssertFalse(pipeline.encode(depth: depth, output: output, configuration: config, command: command))

        var channels = [UInt16](repeating: 0, count: width * height * 2)
        channels.withUnsafeMutableBytes {
            output.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                            from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        func sample(_ x: Int, _ y: Int) -> SIMD2<Float> {
            let start = 2 * (y * width + x)
            return SIMD2(Float(Float16(bitPattern: channels[start])),
                         Float(Float16(bitPattern: channels[start + 1])))
        }
        XCTAssertEqual(sample(4, 4), [1, 0])
        XCTAssertEqual(sample(22, 40).x, 1, accuracy: 0.001)
        XCTAssertEqual(sample(22, 40).y, 3, accuracy: 0.01)
        XCTAssertLessThan(sample(54, 40).x, 0.94)
        XCTAssertEqual(sample(54, 40).y, 3, accuracy: 0.01)
        XCTAssertEqual(sample(65, 40).x, 1, accuracy: 0.001)
        XCTAssertEqual(sample(65, 40).y, 2.79, accuracy: 0.01)
    }
}
