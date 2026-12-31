import AegisCore
import Foundation
import Metal
import ObjectiveC
import simd

/// Serial CPU access to one queue's skinned mesh buffers. Slot outputs may be read
/// by subsequent encoders on the returned command buffer.
package final class SkinDeformationPass {
    package struct Vertex {
        package let point: SIMD4<Float>
        package let normal: SIMD4<Float>
        package let texcoord: SIMD4<Float>
    }

    package struct Output {
        package let vertices: any MTLBuffer
        package let tangents: any MTLBuffer
    }

    package enum Rejection: Error, Equatable {
        case invalidBudget, invalidSlot, slotBusy, wrongCommand, invalidPose
    }

    private enum Submission {
        case direct(any MTLCommandBuffer)
        case snapshot(SceneSnapshotFrame.Observation)

        var busy: Bool {
            let status: MTLCommandBufferStatus
            switch self {
            case .direct(let command): status = command.status
            case .snapshot(let frame):
                if frame.wasAbandoned { return false }
                status = frame.status
            }
            return status != .completed && status != .error
        }
    }

    private struct Slot {
        let palette: any MTLBuffer
        let output: Output
        var submission: Submission?
    }

    // Matches the native submission ring. Each slot owns a palette and both output buffers.
    private static let maximumFramesInFlight = 3
    private let skin: SkinBinding
    private let deformation: StreetMeshSkin.Deformation
    private let grid: SerialComputeGrid
    private let pipeline: any MTLComputePipelineState
    private let positions: any MTLBuffer
    private let tangents: any MTLBuffer
    private let joints: any MTLBuffer
    private let weights: any MTLBuffer
    private var revisedBinding = false
    private var slots: [Slot]
    package let logicalBufferBytes: Int
    // Debug measurement of the synchronous shared-memory copy only.
    // Read on the same serial owner immediately after a successful encode.
    var measurePaletteCopy = false
    private(set) var paletteCopyMS: Double?

    package init(skin: SkinBinding, queue: any MTLCommandQueue, framesInFlight: Int, budgetBytes: Int,
                 deformation: StreetMeshSkin.Deformation = .linear,
                 sharedBudget: ResourceResidencyBudget? = nil) throws {
        self.deformation = deformation
        if deformation == .rigidDualQuaternion {
            guard skin.skeleton.joints.allSatisfy({ $0.restLocal.scale == SIMD3(repeating: 1) })
            else { throw Rejection.invalidPose }
        }
        let vertexCount = skin.mesh.vertices.count
        guard let grid = SerialComputeGrid(queue: queue, width: vertexCount, height: 1) else {
            throw Rejection.invalidBudget
        }
        self.grid = grid
        let vertexBytes = vertexCount * MemoryLayout<Vertex>.stride
        let tangentBytes = vertexCount * MemoryLayout<SIMD4<Float>>.stride
        let jointBytes = vertexCount * MemoryLayout<SIMD4<UInt16>>.stride
        let weightBytes = vertexCount * MemoryLayout<SIMD4<Float>>.stride
        // SkinBinding already bounds the vertex and joint counts before these products.
        let paletteBytes = skin.skeleton.joints.count * MemoryLayout<simd_float4x4>.stride
        let immutableBytes = vertexBytes + tangentBytes + jointBytes + weightBytes
        let slotBytes = vertexBytes + tangentBytes + paletteBytes
        let device = queue.device
        guard (1...Self.maximumFramesInFlight).contains(framesInFlight), budgetBytes >= immutableBytes,
              framesInFlight <= (budgetBytes - immutableBytes) / slotBytes,
              [vertexBytes, tangentBytes, jointBytes, weightBytes, paletteBytes].allSatisfy({ $0 <= device.maxBufferLength })
        else { throw Rejection.invalidBudget }
        logicalBufferBytes = immutableBytes + framesInFlight * slotBytes

        // One resident generation, including unused slots. Reserve before
        // mapping the source arrays or allocating any of the Metal buffers.
        let resident: ResourceResidencyLease?, staging: ResourceResidencyLease?
        if let sharedBudget {
            guard let live = ResourceResidencyEstimate(logicalByteCount: logicalBufferBytes,
                                                        estimatedByteCount: logicalBufferBytes),
                  let temporary = ResourceResidencyEstimate(logicalByteCount: immutableBytes,
                                                             estimatedByteCount: immutableBytes)
            else { throw Rejection.invalidBudget }
            let reservations = try sharedBudget.admitBatch([
                .init(live, to: .resident), .init(temporary, to: .staging)
            ])
            resident = reservations[0]
            staging = reservations[1]
        } else {
            resident = nil
            staging = nil
        }
        defer { withExtendedLifetime(staging) {} }

        let options = MTLCompileOptions()
        // The shader explicitly detects overflow in the blended position and basis.
        if #available(macOS 15, *) { options.mathMode = .safe }
        else { options.fastMathEnabled = false }
        let library = try device.makeLibrary(source: MetalShaderResources.Source.skinDeformation.load(), options: options)
        let kernel = deformation == .linear ? "deform_skin" : "deform_rigid_skin"
        guard let function = library.makeFunction(name: kernel) else { throw RenderError.resources }
        pipeline = try device.makeComputePipelineState(function: function)

        func upload<T>(_ values: [T]) throws -> any MTLBuffer {
            try values.withUnsafeBytes { bytes in
                guard let address = bytes.baseAddress,
                      let buffer = device.makeBuffer(bytes: address, length: bytes.count, options: .storageModeShared)
                else { throw RenderError.resources }
                return buffer
            }
        }

        positions = try upload(skin.mesh.vertices.map {
            Vertex(point: SIMD4($0.position, 1), normal: SIMD4($0.normal, 0), texcoord: SIMD4($0.uv.x, $0.uv.y, 0, 0))
        })
        tangents = try upload(skin.mesh.vertices.map { $0.tangent ?? .zero })
        joints = try upload(skin.influences.map(\.jointIndices))
        weights = try upload(skin.influences.map(\.weights))
        slots = try (0..<framesInFlight).map { _ in
            guard let palette = device.makeBuffer(length: paletteBytes, options: .storageModeShared),
                  let vertices = device.makeBuffer(length: vertexBytes, options: .storageModeShared),
                  let tangents = device.makeBuffer(length: tangentBytes, options: .storageModeShared)
            else { throw RenderError.resources }
            return Slot(palette: palette, output: Output(vertices: vertices, tangents: tangents))
        }
        self.skin = skin

        // The pass can die before a retained-reference command or a borrowed
        // output. Keep the whole ring charged until the last buffer dies.
        if let resident {
            let key = Unmanaged.passUnretained(SkinLeaseKey.shared).toOpaque()
            func retainCharge(_ buffer: any MTLBuffer) {
                objc_setAssociatedObject(buffer, key, resident, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
            for buffer in [positions, tangents, joints, weights] { retainCharge(buffer) }
            for slot in slots {
                retainCharge(slot.palette)
                retainCharge(slot.output.vertices)
                retainCharge(slot.output.tangents)
            }
        }
    }

    // Same indices, UVs and storage. The caller stages every part
    // before changing any shared bytes on the serial encoding thread.
    func checkRestVertices(_ vertices: [SceneMesh.Vertex], policy: SceneMesh.TrianglePolicy,
                           preserveWinding: Bool, influences: [SkinBinding.Influences]? = nil) throws -> SIMD3<Float> {
        guard !slots.contains(where: { $0.submission?.busy == true }) else {
            throw SceneSnapshotRendererError.frameResourcesBusy
        }
        let mesh = skin.mesh
        if let influences, SkinBinding(skeleton: skin.skeleton, mesh: mesh, influences: influences) == nil {
            throw Rejection.invalidPose
        }
        guard vertices.count == mesh.vertices.count,
              !preserveWinding || mesh.preservesWinding(vertices),
              zip(mesh.vertices, vertices).allSatisfy({ $0.tangent == nil && $1.tangent == nil && $0.uv == $1.uv }),
              SceneMesh(vertices: vertices, indices: mesh.indices, materials: mesh.materials,
                        submeshes: mesh.submeshes, trianglePolicy: policy) != nil else {
            throw SceneSnapshotRendererError.invalidPose
        }
        return vertices.reduce(.zero) { simd_max($0, simd_abs($1.position)) }
    }

    func installRestVertices(_ vertices: [SceneMesh.Vertex], influences: [SkinBinding.Influences]? = nil) {
        // The same transaction validates every row against the original
        // skeleton before touching the shared buffers. Undo restores the
        // authored rows without allocating another GPU palette.
        if revisedBinding || influences != nil {
            let rows = influences ?? skin.influences
            let js = joints.contents().bindMemory(to: SIMD4<UInt16>.self, capacity: rows.count)
            let ws = weights.contents().bindMemory(to: SIMD4<Float>.self, capacity: rows.count)
            for i in rows.indices {
                js[i] = rows[i].jointIndices
                ws[i] = rows[i].weights
            }
            revisedBinding = influences != nil
        }
        let output = positions.contents().bindMemory(to: Vertex.self, capacity: vertices.count)
        for (i, v) in vertices.enumerated() {
            output[i] = Vertex(point: SIMD4(v.position, 1), normal: SIMD4(v.normal, 0),
                               texcoord: SIMD4(v.uv.x, v.uv.y, 0, 0))
        }
    }

    /// After a successful encode the caller must submit the command. A slot becomes
    /// available again when Metal reports completion or failure.
    /// Release a slot only when its command was never submitted.
    package func abandonUnsubmitted(_ command: any MTLCommandBuffer) {
        guard command.status == .notEnqueued else { return }
        for index in slots.indices {
            if case .direct(let owner) = slots[index].submission, owner === command {
                slots[index].submission = nil
            }
        }
    }

    package func encode(pose: Skeleton.Pose, slot: Int, command: any MTLCommandBuffer) throws -> Output {
        try encode(pose: pose, slot: slot, command: command, owner: .direct(command)) { _ in true }
    }

    // The frame owns the retaining command. Keeping it here too would
    // keep discarded target generations alive after explicit abandonment.
    func encode(pose: Skeleton.Pose, slot: Int, command: any MTLCommandBuffer,
                frame: SceneSnapshotFrame.Observation, accepts: ([simd_float4x4]) -> Bool) throws -> Output {
        try encode(pose: pose, slot: slot, command: command, owner: .snapshot(frame), accepts: accepts)
    }

    private func encode(pose: Skeleton.Pose, slot: Int, command: any MTLCommandBuffer,
                        owner: Submission, accepts: ([simd_float4x4]) -> Bool) throws -> Output {
        paletteCopyMS = nil
        guard grid.accepts(command) else { throw Rejection.wrongCommand }
        guard slots.indices.contains(slot) else { throw Rejection.invalidSlot }
        guard slots[slot].submission?.busy != true else { throw Rejection.slotBusy }
        guard let palette = deformation.palette(skin: skin, pose: pose), accepts(palette) else {
            throw Rejection.invalidPose
        }
        let buffers = slots[slot]
        let count = skin.mesh.vertices.count
        let vertexBytes = count * MemoryLayout<Vertex>.stride
        let tangentBytes = count * MemoryLayout<SIMD4<Float>>.stride
        let jointBytes = count * MemoryLayout<SIMD4<UInt16>>.stride
        let paletteBytes = palette.count * MemoryLayout<simd_float4x4>.stride
        let bindings: [SerialComputeGrid.BufferBinding] = [
            .init(positions, index: 0, minimumBytes: vertexBytes, access: .read),
            .init(tangents, index: 1, minimumBytes: tangentBytes, access: .read),
            .init(joints, index: 2, minimumBytes: jointBytes, access: .read),
            .init(weights, index: 3, minimumBytes: tangentBytes, access: .read),
            .init(buffers.palette, index: 4, minimumBytes: paletteBytes, access: .read),
            .init(buffers.output.vertices, index: 5, minimumBytes: vertexBytes, access: .write),
            .init(buffers.output.tangents, index: 6, minimumBytes: tangentBytes, access: .write)
        ]
        let width = min(count, pipeline.threadExecutionWidth, pipeline.maxTotalThreadsPerThreadgroup)
        guard grid.encodePrepared(command: command, pipeline: pipeline,
            group: MTLSize(width: width, height: 1, depth: 1), buffers: bindings, prepare: {
                palette.withUnsafeBytes { bytes in
                    if let base = bytes.baseAddress {
                        let start = self.measurePaletteCopy ? DispatchTime.now().uptimeNanoseconds : nil
                        buffers.palette.contents().copyMemory(from: base, byteCount: bytes.count)
                        if let start {
                            self.paletteCopyMS = Double(DispatchTime.now().uptimeNanoseconds - start)/1_000_000
                        }
                    }
                }
            }) != nil else { throw RenderError.resources }
        slots[slot].submission = owner
        return buffers.output
    }
}

private final class SkinLeaseKey: NSObject, @unchecked Sendable {
    static let shared = SkinLeaseKey()
}
