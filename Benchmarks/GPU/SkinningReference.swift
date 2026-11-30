import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum SkinningReferenceError: Error {
    case invalidFixture, invalidCommand, positionMismatch(Float), imageMismatch, missingGPUTime
}

private let skinningShader = """
#include <metal_stdlib>
using namespace metal;

kernel void skin_positions(
    device const float4 *rest [[buffer(0)]],
    device const ushort4 *joints [[buffer(1)]],
    device const float4 *weights [[buffer(2)]],
    device const float4x4 *palette [[buffer(3)]],
    device float4 *output [[buffer(4)]],
    uint index [[thread_position_in_grid]]
) {
    float4 value = 0.0f;
    for (uint lane = 0; lane < 4; ++lane) {
        value += (palette[joints[index][lane]] * rest[index]) * weights[index][lane];
    }
    output[index] = value;
}
vertex float4 silhouette_vertex(uint index [[vertex_id]], device const float4 *positions [[buffer(0)]]) {
    return positions[index];
}
fragment float4 silhouette_fragment() {
    return float4(0.8f, 0.3f, 0.05f, 1.0f);
}
"""

private struct SkinningReport: Encodable {
    let device: String
    let vertices: Int
    let joints: Int
    let maximumPositionError: Float
    let restPixelsMatch: Bool
    let posedPixelsMatch: Bool
    let animatedPixels: Int
    let width: Int
    let height: Int
    let logicalSkinningBufferBytes: Int
    let computeOnlyCommandMedianMS: Double
    let computeOnlyCommandP95MS: Double
    let timedSubmissions: Int
}

func runSkinningReference() throws {
    let size = 256
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
          let plan = OffscreenFramePlan(width: size, height: size, maximumBufferBytes: device.maxBufferLength,
                                        budgetBytes: 2 * 1024 * 1024) else { throw SkinningReferenceError.invalidFixture }
    let root = try require(Skeleton.Transform())
    let pivot: Float = -0.25
    let child = try require(Skeleton.Transform(translation: [pivot, 0, 0]))
    let turn = try require(Skeleton.Transform(translation: [pivot, 0, 0],
                                               rotationXYZW: [0, 0, sin(.pi / 4), cos(.pi / 4)]))
    let skeleton = try require(Skeleton(id: 1, joints: [
        .init(id: 1, parentIndex: nil, restLocal: root), .init(id: 2, parentIndex: 0, restLocal: child)
    ], maximumJoints: 2))
    let columns: [Float] = [-0.65, pivot, 0.05, 0.45]
    let vertices = columns.flatMap { x in
        [-0.14 as Float, 0.14].map { y in
            SceneMesh.Vertex(position: [x, y, 0], normal: [0, 0, 1])
        }
    }
    let indices: [UInt16] = [0, 2, 1, 1, 2, 3, 2, 4, 3, 3, 4, 5, 4, 6, 5, 5, 6, 7]
    let mesh = try require(SceneMesh(vertices: vertices, indices: indices, linearColor: [1, 1, 1]))
    let childWeights: [Float] = [0, 0, 0.25, 0.25, 0.65, 0.65, 1, 1]
    let influences = try childWeights.map {
        try require(SkinBinding.Influences(jointIndices: [0, 1, 0, 0], weights: [1 - $0, $0, 0, 0]))
    }
    let skin = try require(SkinBinding(skeleton: skeleton, mesh: mesh, influences: influences))
    let posed = try require(skeleton.pose(localTransforms: [root, turn]))
    let restPalette = try require(skin.palette(for: skeleton.restPose))
    let posedPalette = try require(skin.palette(for: posed))
    let rest = vertices.map { SIMD4($0.position, 1) }
    // Independent quarter-turn oracle around the child pivot. No skeleton matrices or
    // Metal output enter this calculation.
    let oracle = zip(rest, childWeights).map { position, childWeight in
        let rotated: SIMD4<Float> = [pivot - position.y, position.x - pivot, position.z, 1]
        return position * (1 - childWeight) + rotated * childWeight
    }

    let library = try device.makeLibrary(source: skinningShader, options: nil)
    let compute = try device.makeComputePipelineState(function: require(library.makeFunction(name: "skin_positions")))
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = try require(library.makeFunction(name: "silhouette_vertex"))
    descriptor.fragmentFunction = try require(library.makeFunction(name: "silhouette_fragment"))
    descriptor.colorAttachments[0].pixelFormat = ToneMapPass.outputFormat
    descriptor.depthAttachmentPixelFormat = StreetRenderer.depthFormat
    let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)

    func buffer<T>(_ values: [T]) throws -> any MTLBuffer {
        try values.withUnsafeBytes { bytes in
            guard let address = bytes.baseAddress else { throw SkinningReferenceError.invalidFixture }
            return try require(device.makeBuffer(bytes: address, length: bytes.count, options: .storageModeShared))
        }
    }

    let positions = try buffer(rest)
    let joints = try buffer(influences.map(\.jointIndices))
    let weights = try buffer(influences.map(\.weights))
    let bind = try buffer(restPalette)
    let turnPalette = try buffer(posedPalette)
    let expected = try buffer(oracle)
    let indexBuffer = try buffer(indices)
    let deformed = try require(device.makeBuffer(length: positions.length, options: .storageModeShared))

    func encodeSkin(_ command: any MTLCommandBuffer, palette: any MTLBuffer) throws {
        let encoder = try require(command.makeComputeCommandEncoder())
        encoder.setComputePipelineState(compute)
        for (slot, value) in [positions, joints, weights, palette, deformed].enumerated() {
            encoder.setBuffer(value, offset: 0, index: slot)
        }
        encoder.dispatchThreads(MTLSize(width: rest.count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: min(rest.count, compute.threadExecutionWidth),
                                                               height: 1, depth: 1))
        encoder.endEncoding()
    }

    func submit(_ command: any MTLCommandBuffer) throws {
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw SkinningReferenceError.invalidCommand }
    }

    func capture(_ renderPositions: any MTLBuffer, skinPalette: (any MTLBuffer)? = nil) throws -> Data {
        let command = try require(queue.makeCommandBuffer())
        if let skinPalette { try encodeSkin(command, palette: skinPalette) }
        let encoder = try require(command.makeRenderCommandEncoder(descriptor: targets.makeScenePass()))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(renderPositions, offset: 0, index: 0)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: indices.count, indexType: .uint16,
                                      indexBuffer: indexBuffer, indexBufferOffset: 0)
        encoder.endEncoding()
        try targets.encodeReadback(command)
        try submit(command)
        return Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
    }

    let directRest = try capture(positions)
    let skinRest = try capture(deformed, skinPalette: bind)
    let skinPose = try capture(deformed, skinPalette: turnPalette)
    let cpuPose = try capture(expected)
    let actual = deformed.contents().assumingMemoryBound(to: SIMD4<Float>.self)
    var error: Float = 0
    for index in oracle.indices {
        let delta = simd_abs(actual[index] - oracle[index])
        guard delta.indices.allSatisfy({ delta[$0].isFinite }) else { throw SkinningReferenceError.invalidCommand }
        error = max(error, simd_reduce_max(delta))
    }
    guard error <= 0.00001 else { throw SkinningReferenceError.positionMismatch(error) }

    let animatedPixels = stride(from: 0, to: directRest.count, by: 4).reduce(into: 0) { count, index in
        if !directRest[index..<(index + 4)].elementsEqual(skinPose[index..<(index + 4)]) { count += 1 }
    }
    guard directRest == skinRest, skinPose == cpuPose, animatedPixels > 100 else {
        throw SkinningReferenceError.imageMismatch
    }

    var timings: [Double] = []
    for sample in 0..<28 {
        let command = try require(queue.makeCommandBuffer())
        try encodeSkin(command, palette: turnPalette)
        try submit(command)
        let duration = (command.gpuEndTime - command.gpuStartTime) * 1000
        guard duration.isFinite, duration > 0 else { throw SkinningReferenceError.missingGPUTime }
        if sample >= 4 { timings.append(duration) }
    }
    let statistics = try require(FrameStatistics(milliseconds: timings))
    let logicalBytes = [positions, joints, weights, turnPalette, deformed].reduce(0) { $0 + $1.length }
    let report = SkinningReport(device: device.name, vertices: rest.count, joints: skeleton.joints.count,
                                maximumPositionError: error, restPixelsMatch: directRest == skinRest,
                                posedPixelsMatch: skinPose == cpuPose, animatedPixels: animatedPixels, width: size,
                                height: size, logicalSkinningBufferBytes: logicalBytes,
                                computeOnlyCommandMedianMS: statistics.medianMilliseconds,
                                computeOnlyCommandP95MS: statistics.p95Milliseconds, timedSubmissions: timings.count)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    print(String(decoding: try encoder.encode(report), as: UTF8.self))
}

private func require<T>(_ value: T?) throws -> T {
    guard let value else { throw SkinningReferenceError.invalidFixture }
    return value
}
