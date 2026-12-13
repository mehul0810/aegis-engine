import Foundation
import Metal
import simd
import XCTest

final class StreetNormalTransformTests: XCTestCase {
    func testNonUniformScaleTransformsSlopedNormalOnGPU() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw XCTSkip("Metal device unavailable")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Shaders/Geometry/Street.metal"), encoding: .utf8)
            + "\nfragment float4 testNormal(Varying v [[stage_in]]) { return float4(normalize(v.normal) * 0.5f + 0.5f, 1); }\n"
            + "\nfragment float4 testTangent(Varying v [[stage_in]]) { return float4(normalize(v.tangent.xyz) * 0.5f + 0.5f, v.tangent.w); }\n"
        let library = try device.makeLibrary(source: source, options: nil)
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.vertexFunction = library.makeFunction(name: "street_vertex")
        pipeline.fragmentFunction = library.makeFunction(name: "testNormal")
        pipeline.colorAttachments[0].pixelFormat = .rgba32Float
        let state = try device.makeRenderPipelineState(descriptor: pipeline)
        let n: Float = 0.70710678
        let vertices: [SIMD4<Float>] = [
            [-0.5, -1, 0, 1], [n, n, 0, 0], .zero,
            [0.5, -1, 0, 1], [n, n, 0, 0], .zero,
            [0, 1, 0, 1], [n, n, 0, 0], .zero
        ]
        let instance: [SIMD4<Float>] = [.zero, [2, 1, 1, 0], [1, 1, 1, 1]]
        let camera: [SIMD4<Float>] = [[1,0,0,0], [0,1,0,0], [0,0,1,0], [0,0,0,1]] + Array(repeating: .zero, count: 7)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 16, height: 16, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .renderTarget
        let target = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let render = MTLRenderPassDescriptor()
        render.colorAttachments[0].texture = target
        render.colorAttachments[0].loadAction = .clear
        render.colorAttachments[0].storeAction = .store
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: render))
        encoder.setRenderPipelineState(state)
        vertices.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 0) }
        instance.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 1) }
        camera.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 2) }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        var result = [Float](repeating: 0, count: 4)
        result.withUnsafeMutableBytes { target.getBytes($0.baseAddress!, bytesPerRow: 16, from: MTLRegionMake2D(8, 8, 1, 1), mipmapLevel: 0) }
        XCTAssertEqual(result[0], 0.5 + 0.5 / sqrt(5), accuracy: 0.002)
        XCTAssertEqual(result[1], 0.5 + 1 / sqrt(5), accuracy: 0.002)

        pipeline.vertexFunction = library.makeFunction(name: "street_vertex_tangent")
        pipeline.fragmentFunction = library.makeFunction(name: "testTangent")
        let tangentState = try device.makeRenderPipelineState(descriptor: pipeline)
        let tangents = Array(repeating: SIMD4<Float>(n, -n, 0, 1), count: 3)
        func tangentSample(scale: SIMD4<Float>) throws -> [Float] {
            let transformed: [SIMD4<Float>] = [.zero, scale, [1, 1, 1, 1]]
            let cmd = try XCTUnwrap(queue.makeCommandBuffer())
            let draw = try XCTUnwrap(cmd.makeRenderCommandEncoder(descriptor: render))
            draw.setRenderPipelineState(tangentState)
            vertices.withUnsafeBytes { draw.setVertexBytes($0.baseAddress!, length: $0.count, index: 0) }
            transformed.withUnsafeBytes { draw.setVertexBytes($0.baseAddress!, length: $0.count, index: 1) }
            camera.withUnsafeBytes { draw.setVertexBytes($0.baseAddress!, length: $0.count, index: 2) }
            tangents.withUnsafeBytes { draw.setVertexBytes($0.baseAddress!, length: $0.count, index: 3) }
            draw.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            draw.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            XCTAssertEqual(cmd.status, .completed)
            var pixel = [Float](repeating: 0, count: 4)
            pixel.withUnsafeMutableBytes { target.getBytes($0.baseAddress!, bytesPerRow: 16, from: MTLRegionMake2D(8, 8, 1, 1), mipmapLevel: 0) }
            return pixel
        }
        let mirrored = try tangentSample(scale: [-2, 1, 1, 0])
        XCTAssertEqual(mirrored[0], 0.5 - 1 / sqrt(5), accuracy: 0.002)
        XCTAssertEqual(mirrored[1], 0.5 - 0.5 / sqrt(5), accuracy: 0.002)
        XCTAssertEqual(mirrored[3], -1, accuracy: 0.002)
        let collapsed = try tangentSample(scale: [2, 1, 0, 0])
        XCTAssertTrue(collapsed.allSatisfy(\.isFinite))
        XCTAssertEqual(collapsed[0], 0.5 + 1 / sqrt(5), accuracy: 0.002)
        XCTAssertEqual(collapsed[1], 0.5 - 0.5 / sqrt(5), accuracy: 0.002)
    }
}
