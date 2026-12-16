import AegisCore
import AegisMetal
import Metal
import simd
import XCTest

final class StaticDrawCullingPassTests: XCTestCase {
    typealias Box = StaticDrawCullingPass.Box

    func testInvalidBoundsAndCount() {
        XCTAssertNil(Box(minimum: .zero, maximum: [-1,1,1], vertexCount: 3))
        XCTAssertNil(Box(minimum: [.nan,0,0], maximum: .zero, vertexCount: 3))
        XCTAssertNil(Box(minimum: .zero, maximum: .zero, vertexCount: 0))
        XCTAssertNil(Box(minimum: .zero, maximum: .zero, vertexCount: Int.max))
    }

    func testNearestPointAndFullDetailRecovery() throws {
        for coarse in [-1, 0, 2, 9] {
            XCTAssertNil(Box(minimum:.zero, maximum:.zero, vertexCount:6, coarseVertexCount:coarse))
        }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let pass = try StaticDrawCullingPass(device:device)
        let box = try XCTUnwrap(Box(minimum:[-1,-1,0], maximum:[1,1,1], vertexCount:6, coarseVertexCount:3))
        let m = matrix_identity_float4x4
        XCTAssertNil(pass.encode(command:command, boxes:[box], matrix:m, eye:.zero, coarseBeyond:0))
        XCTAssertNil(pass.encode(command:command, boxes:[box], matrix:m, eye:[0,.nan,0], coarseBeyond:10))
        let buffers = try [Float(11), 12, 0].map { x in
            try XCTUnwrap(pass.encode(command:command, boxes:[box], matrix:m, eye:[x,0,0], coarseBeyond:10))
        }
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status,.completed)
        XCTAssertEqual(buffers.map { $0.contents().load(as:UInt32.self) }, [6,3,6])
    }

    func testIndependentIndirectBuffersMatchCPU() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let pass = try StaticDrawCullingPass(device: device)
        let points: [SIMD3<Float>] = [[0,0,0], [1,1,1], [-1,-1,0], [2,0,0], [0,0,-1], [0,0,2], [0,2,0]]
        let boxes = points.enumerated().map { index, point in
            Box(minimum: point, maximum: point, vertexCount: (index + 1) * 3)!
        }
        let identity = matrix_identity_float4x4
        var moved = identity
        moved.columns.3.x = -2
        var invalid = identity
        invalid.columns.2.y = .infinity
        XCTAssertNil(pass.encode(command: command, boxes: [], matrix: identity))
        XCTAssertNil(pass.encode(command: command, boxes: boxes, matrix: invalid))
        XCTAssertNil(pass.encode(command: command, boxes: Array(repeating: boxes[0],
            count: StaticDrawCullingPass.maximumCount + 1), matrix: identity))
        let views = [identity, moved]
        let outputs = try views.map { try XCTUnwrap(pass.encode(command: command, boxes: boxes, matrix: $0)) }
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        XCTAssertNil(pass.encode(command: command, boxes: boxes, matrix: identity))
        for (output, matrix) in zip(outputs, views) {
            for (index, point) in points.enumerated() {
                let bounds = StaticClipBounds(minimum: point, maximum: point)!
                let offset = index * StaticDrawCullingPass.stride
                let args = output.contents().load(fromByteOffset: offset, as: MTLDrawPrimitivesIndirectArguments.self)
                XCTAssertEqual(args.vertexCount, UInt32((index + 1) * 3))
                XCTAssertEqual(args.instanceCount, bounds.outside(matrix) ? 0 : 1)
                XCTAssertEqual(args.vertexStart, 0)
                XCTAssertEqual(args.baseInstance, 0)
            }
        }
    }
}
