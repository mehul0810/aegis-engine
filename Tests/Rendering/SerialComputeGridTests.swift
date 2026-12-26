import AegisMetal
import Metal
import XCTest

final class SerialComputeGridTests: XCTestCase {
    private static let shader = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void fill(device uint *out [[buffer(0)]],
                         constant uint &value [[buffer(1)]], uint i [[thread_position_in_grid]]) {
            out[i] = value + i;
        }
        kernel void increment(device const uint *input [[buffer(0)]],
                              device uint *out [[buffer(1)]], uint i [[thread_position_in_grid]]) {
            out[i] = input[i] + 1;
        }
        """

    func testRejectsInvalidBindingsThenEncodesDependencyInSameCommand() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let other = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let fill = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "fill")))
        let increment = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "increment")))
        let grid = try XCTUnwrap(SerialComputeGrid(queue: queue, width: 8, height: 1))
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let scratch = try XCTUnwrap(device.makeBuffer(length: 32, options: .storageModeShared))
        let result = try XCTUnwrap(device.makeBuffer(length: 32, options: .storageModeShared))
        let group = MTLSize(width: 8, height: 1, depth: 1)
        let write = SerialComputeGrid.BufferBinding(scratch, index: 0, minimumBytes: 32, access: .write)
        let bytes = withUnsafeBytes(of: UInt32(12)) { Array($0) }
        let constants = [SerialComputeGrid.InlineBinding(index: 1, bytes: bytes)]
        XCTAssertNil(grid.encode(command: try XCTUnwrap(other.makeCommandBuffer()), pipeline: fill,
            group: group, buffers: [write], constants: constants))
        XCTAssertNil(grid.encode(command: try XCTUnwrap(queue.makeCommandBufferWithUnretainedReferences()),
            pipeline: fill, group: group, buffers: [write], constants: constants))
        XCTAssertNil(grid.encode(command: command, pipeline: fill, group: MTLSize(width: Int.max, height: 1, depth: 1),
            buffers: [write], constants: constants))
        XCTAssertNil(grid.encode(command: command, pipeline: fill, group: group,
            buffers: [.init(scratch, index: 0, offset: 16, minimumBytes: 32, access: .write)], constants: constants))
        XCTAssertNil(grid.encode(command: command, pipeline: fill, group: group,
            buffers: [.init(scratch, index: 0, offset: 1, minimumBytes: 4, access: .write)], constants: constants))
        XCTAssertNil(grid.encode(command: command, pipeline: fill, group: group,
            buffers: [write], constants: [.init(index: 0, bytes: bytes)]))
        XCTAssertNil(grid.encode(command: command, pipeline: increment, group: group,
            buffers: [.init(scratch, index: 0, minimumBytes: 32, access: .read),
                      .init(scratch, index: 1, minimumBytes: 32, access: .write)]))
        let tooSmall = try XCTUnwrap(SerialComputeGrid(queue: queue, width: 8, height: 1, maximumBindingBytes: 31))
        XCTAssertNil(tooSmall.admission(command: command, pipeline: fill, group: group,
            buffers: [write], constants: constants))
        let untracked = try XCTUnwrap(device.makeBuffer(length: 32,
            options: [.storageModeShared, .hazardTrackingModeUntracked]))
        XCTAssertNil(grid.admission(command: command, pipeline: fill, group: group,
            buffers: [.init(untracked, index: 0, minimumBytes: 32, access: .write)], constants: constants))

        let admitted = try XCTUnwrap(grid.encode(command: command, pipeline: fill,
            group: group, buffers: [write], constants: constants))
        XCTAssertEqual(admitted.threads, 8)
        XCTAssertEqual(admitted.resourceCount, 1)
        XCTAssertGreaterThanOrEqual(admitted.bindingBytes, 36)
        XCTAssertNotNil(grid.encode(command: command, pipeline: increment, group: group,
            buffers: [.init(scratch, index: 0, minimumBytes: 32, access: .read),
                      .init(result, index: 1, minimumBytes: 32, access: .write)]))
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        let values = result.contents().assumingMemoryBound(to: UInt32.self)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: values, count: 8)), (13...20).map { UInt32($0) })
        XCTAssertNil(grid.encode(command: command, pipeline: fill, group: group,
            buffers: [write], constants: constants))
    }

    func testRejectsMismatchedTextureAccessAndBoundsBeforeEncoding() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: HDRLightingLookupPassTests.shader, options: nil)
        let pipeline = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "writeLookup")))
        let grid = try XCTUnwrap(SerialComputeGrid(queue: queue, width: 13, height: 7))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
            width: 13, height: 7, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .private
        let readOnly = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        descriptor.usage = [.shaderRead, .shaderWrite]
        let writable = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let group = MTLSize(width: 8, height: 4, depth: 1)
        let constants = [SerialComputeGrid.InlineBinding(index: 0,
            bytes: withUnsafeBytes(of: SIMD4<Float>.zero) { Array($0) })]
        XCTAssertNil(grid.encode(command: command, pipeline: pipeline, group: group,
            textures: [.init(readOnly, index: 0, width: 13, height: 7, format: .rgba16Float, access: .write)],
            constants: constants))
        XCTAssertNil(grid.encode(command: command, pipeline: pipeline, group: group,
            textures: [.init(writable, index: 0, width: 12, height: 7, format: .rgba16Float, access: .write)],
            constants: constants))
        XCTAssertNil(grid.encode(command: command, pipeline: pipeline, group: group,
            textures: [.init(writable, index: 0, width: 13, height: 7, format: .rgba32Float, access: .write)],
            constants: constants))
        XCTAssertNil(grid.encode(command: command, pipeline: pipeline, group: group,
            textures: [.init(writable, index: 0, width: 13, height: 7, format: .rgba16Float, access: .write)],
            constants: [.init(index: 0, bytes: [UInt8](repeating: 0, count: 4_097))]))
        XCTAssertNotNil(grid.encode(command: command, pipeline: pipeline, group: group,
            textures: [.init(writable, index: 0, width: 13, height: 7, format: .rgba16Float, access: .write)],
            constants: constants))
        // This caller owns the unsubmitted test command and discards it; no
        // persistent scheduler slot or resource ledger was acquired.
        XCTAssertEqual(command.status, .notEnqueued)
    }

    func testBatchPreflightsInvalidSecondDispatchAndAggregateWork() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Requires Metal") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let fill = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "fill")))
        let increment = try device.makeComputePipelineState(function: XCTUnwrap(library.makeFunction(name: "increment")))
        let grid = try XCTUnwrap(SerialComputeGrid(queue: queue, width: 8, height: 1))
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let scratch = try XCTUnwrap(device.makeBuffer(length: 32, options: .storageModeShared))
        let result = try XCTUnwrap(device.makeBuffer(length: 32, options: .storageModeShared))
        let group = MTLSize(width: 8, height: 1, depth: 1)
        let first = SerialComputeGrid.Dispatch(pipeline: fill, group: group,
            buffers: [.init(scratch, index: 0, minimumBytes: 32, access: .write)],
            constants: [.init(index: 1, bytes: withUnsafeBytes(of: UInt32(12)) { Array($0) })])
        let second = SerialComputeGrid.Dispatch(pipeline: increment, group: group,
            buffers: [.init(scratch, index: 0, minimumBytes: 32, access: .read),
                      .init(result, index: 1, minimumBytes: 32, access: .write)])
        let invalid = SerialComputeGrid.Dispatch(pipeline: increment, group: group)
        XCTAssertEqual(grid.encodeBatch(command: command, dispatches: [first, invalid]), .rejected)
        XCTAssertEqual(grid.encodeBatch(command: command, dispatches: [first, second],
                                        maximumAggregateThreads: 15), .rejected)
        XCTAssertEqual(grid.encodeBatch(command: command, dispatches: [first, second],
                                        maximumAggregateBindingBytes: 31), .rejected)
        let outcome = grid.encodeBatch(command: command, dispatches: [first, second],
                                       maximumAggregateThreads: 16)
        guard case .encoded(let admitted) = outcome else { return XCTFail("Expected complete serial batch") }
        XCTAssertEqual(admitted.map(\.threads), [8, 8])
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        let values = result.contents().assumingMemoryBound(to: UInt32.self)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: values, count: 8)), (13...20).map { UInt32($0) })
    }
}
