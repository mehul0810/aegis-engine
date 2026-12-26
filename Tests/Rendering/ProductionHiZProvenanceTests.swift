import Metal
import simd
import XCTest
@testable import AegisMetal

final class ProductionHiZProvenanceTests: XCTestCase {
    func testHiZHistoryRequiresCompletedCompatibleCameraAndScene() {
        typealias Key = ProductionForwardV2Pass.HiZHistoryKey
        let view = matrix_identity_float4x4
        let original = Key(viewProjection: view, frustum: .init(viewProjection: view),
            occluderRevision: 12, instanceCount: 2, batchCount: 1)
        var moved = view
        moved.columns.3.x = 1
        let changedCamera = Key(viewProjection: moved, frustum: .init(viewProjection: moved),
            occluderRevision: 12, instanceCount: 2, batchCount: 1)
        let changedScene = Key(viewProjection: view, frustum: .init(viewProjection: view),
            occluderRevision: 13, instanceCount: 2, batchCount: 1)
        let changedPartition = Key(viewProjection: view, frustum: .init(viewProjection: view),
            occluderRevision: 12, instanceCount: 2, batchCount: 2)
        func permits(_ prior: Key?, _ current: Key?, complete: Bool = true, idle: Bool = true,
                     requested: Bool = true) -> Bool {
            Key.permitsReuse(requested: requested, prior: prior, current: current,
                previousCompleted: complete, pyramidIdle: idle)
        }
        XCTAssertFalse(permits(nil, original))
        XCTAssertFalse(permits(original, nil))
        XCTAssertFalse(permits(original, original, complete: false))
        XCTAssertFalse(permits(original, original, idle: false))
        XCTAssertFalse(permits(original, original, requested: false))
        XCTAssertFalse(permits(original, changedCamera))
        XCTAssertFalse(permits(original, changedScene))
        XCTAssertFalse(permits(original, changedPartition))
        XCTAssertTrue(permits(original, original))
    }

    func testDrawBaseOffsetMustMatchPartitionBeforeEncoding() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let offsets: [UInt32] = [0, 2]
        let buffer = try XCTUnwrap(offsets.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        })
        let plan = try XCTUnwrap(GPUCullPlan(instanceCount: 4, batchCount: 2, maximumBytes: 65536))
        func admits(_ index: Int, _ offset: UInt32) -> Bool {
            ProductionFramePipeline.batchesMatchCullPartition([.init(batchBaseOffset: offset, batchIndex: index)],
                plan: plan, offsets: buffer, device: device)
        }
        XCTAssertTrue(admits(0, 0))
        XCTAssertTrue(admits(1, 2))
        XCTAssertFalse(admits(1, 0))
        XCTAssertFalse(admits(0, UInt32.max))
        XCTAssertFalse(admits(-1, 0))
        XCTAssertFalse(admits(2, 0))
    }
}
