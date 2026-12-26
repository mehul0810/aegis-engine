import AegisMetal
import Metal
import simd
import XCTest

final class GPUCullPartitionTests: XCTestCase {
    func testMalformedAndOverlappingBatchRangesAreRefusedBeforeEncoding() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw XCTSkip("Metal unavailable") }
        let shader = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Shaders/Compute/CullInstances.metal")
        let library = try device.makeLibrary(source: String(contentsOf: shader, encoding: .utf8), options: nil)
        let pass = try GPUCullPass(device: device, library: library)
        let plan = try XCTUnwrap(GPUCullPlan(instanceCount: 4, batchCount: 2, maximumBytes: 65_536))
        func buffer<T>(_ values: [T]) throws -> any MTLBuffer {
            try values.withUnsafeBytes { raw in
                try XCTUnwrap(device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared))
            }
        }
        let bounds = try buffer((0..<4).map { _ in GPUCullPlan.InstanceBound(center: .zero, radius: 1, batchIndex: 0) })
        let visible = try buffer([UInt32](repeating: 0, count: 4))
        let counts = try buffer([UInt32(99), 99])
        let args = try buffer((0..<2).map { _ in MTLDrawIndexedPrimitivesIndirectArguments(
            indexCount: 3, instanceCount: 9, indexStart: 0, baseVertex: 0, baseInstance: 0) })
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        func encode(_ offsets: [UInt32], _ capacities: [UInt32]) throws -> Bool {
            try pass.encode(command: command, plan: plan,
                frustum: GPUCullPlan.FrustumPlanes(viewProjection: matrix_identity_float4x4),
                boundsBuffer: bounds, batchBaseOffsetsBuffer: buffer(offsets),
                batchCapacitiesBuffer: buffer(capacities), visibleIndicesBuffer: visible,
                batchCountsBuffer: counts, indirectArgsBuffer: args)
        }
        XCTAssertFalse(try encode([0, 2], [3, 2]))
        XCTAssertFalse(try encode([0, 3], [3, 2]))
        XCTAssertFalse(try encode([0, .max], [1, 1]))
        XCTAssertTrue(try encode([0, 2], [2, 2]))
    }
}
