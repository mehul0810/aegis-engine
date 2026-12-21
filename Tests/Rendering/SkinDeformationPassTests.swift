import AegisCore
import AegisMetal
import Metal
import simd
import XCTest

final class SkinDeformationPassTests: XCTestCase {
    private func fixture() throws -> SkinBinding {
        let rest = try XCTUnwrap(Skeleton.Transform())
        let skeleton = try XCTUnwrap(Skeleton(id: 1, joints: [
            .init(id: 1, parentIndex: nil, restLocal: rest),
            .init(id: 2, parentIndex: 0, restLocal: rest)
        ], maximumJoints: 2))
        let normal = simd_normalize(SIMD3<Float>(1, 0, 1))
        let positions: [SIMD3<Float>] = [[0, 1, 0], [1, 0, 0], [1, 1, 0]]
        let vertices = positions.map {
            SceneMesh.Vertex(position: $0, normal: normal, uv: [0.25, 0.75], tangent: [0, 1, 0, -1])
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 1, 1]))
        let influences = try [Float(0), 0.5, 1].map {
            try XCTUnwrap(SkinBinding.Influences(jointIndices: [0, 1, 0, 0], weights: [1 - $0, $0, 0, 0]))
        }
        return try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: mesh, influences: influences))
    }

    private func assertVector(_ actual: SIMD4<Float>, _ expected: SIMD4<Float>,
                              file: StaticString = #filePath, line: UInt = #line) {
        for lane in 0..<4 { XCTAssertEqual(actual[lane], expected[lane], accuracy: 0.00001, file: file, line: line) }
    }

    func testSharedRingAdmissionRollbackAndLastBufferRelease() async throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let gate = device.makeSharedEvent() else { throw XCTSkip("Metal shared event unavailable") }
        defer { gate.signaledValue = 1 }
        let skin = try fixture()
        // Three 88-byte source rows and two (128-byte palette + 192-byte output) slots.
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 264,
            maximumResidentEstimatedBytes: 904, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: 1168, maximumTotalLogicalBytes: 1168, maximumLiveLeaseCount: 3)))
        func ring() throws -> SkinDeformationPass {
            try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 2,
                                    budgetBytes: 904, sharedBudget: ledger)
        }
        let pressure = try ledger.admit(XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: 1,
                                                                           estimatedByteCount: 1)), to: .staging)
        XCTAssertThrowsError(try ring()) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .phaseBudgetExceeded(phase: .staging, requiredEstimatedByteCount: 265, limit: 264))
        }
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 1)
        XCTAssertEqual(ledger.snapshot.resident.estimatedByteCount, 0)
        XCTAssertTrue(ledger.release(pressure))

        let command = try XCTUnwrap(queue.makeCommandBuffer())
        command.encodeWaitForEvent(gate, value: 1)
        try autoreleasepool {
            let pass = try ring()
            XCTAssertEqual(ledger.snapshot.peakEstimatedByteCount, 1168)
            XCTAssertEqual(ledger.snapshot.staging.estimatedByteCount, 0)
            _ = try pass.encode(pose: skin.skeleton.restPose, slot: 1, command: command)
            command.commit()
        }
        XCTAssertEqual(ledger.snapshot.currentEstimatedByteCount, 904)
        XCTAssertThrowsError(try ring()) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .phaseBudgetExceeded(phase: .resident, requiredEstimatedByteCount: 1808, limit: 904))
        }
        gate.signaledValue = 1
        await command.completed()
        XCTAssertEqual(command.status, .completed)
        let drained = try await ledger.waitForDrain(timeout: .milliseconds(500))
        XCTAssertNotNil(drained)

        // A caller can also retain a single output independently of the pass.
        var borrowed: (any MTLBuffer)? = try autoreleasepool {
            let pass = try ring()
            let next = try XCTUnwrap(queue.makeCommandBuffer())
            let output = try pass.encode(pose: skin.skeleton.restPose, slot: 0, command: next)
            next.commit()
            next.waitUntilCompleted()
            XCTAssertEqual(next.status, .completed)
            return output.tangents
        }
        let blocked = try await ledger.waitForDrain(timeout: .milliseconds(10))
        withExtendedLifetime(borrowed) {
            XCTAssertNil(blocked)
            XCTAssertEqual(ledger.snapshot.currentLogicalByteCount, 904)
        }
        borrowed = nil
        let final = try await ledger.waitForDrain(timeout: .milliseconds(500))
        XCTAssertNotNil(final)
    }

    func testAbandonedCommandReleasesOnlyItsUnsubmittedSkinSlot() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else { throw XCTSkip("Metal unavailable") }
        let skin = try fixture()
        let pass = try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 1, budgetBytes: 4096)
        XCTAssertNil(SerialComputeGrid(queue: queue, width: Int.max, height: Int.max))
        XCTAssertNil(SerialComputeGrid(queue: queue, width: 4096, height: 257))
        XCTAssertNotNil(SerialComputeGrid(queue: queue, width: 4096, height: 256))
        let unsafe = try XCTUnwrap(queue.makeCommandBufferWithUnretainedReferences())
        XCTAssertThrowsError(try pass.encode(pose: skin.skeleton.restPose, slot: 0, command: unsafe)) {
            XCTAssertEqual($0 as? SkinDeformationPass.Rejection, .wrongCommand)
        }
        let abandoned = try XCTUnwrap(queue.makeCommandBuffer())
        _ = try pass.encode(pose: skin.skeleton.restPose, slot: 0, command: abandoned)
        let next = try XCTUnwrap(queue.makeCommandBuffer())
        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        next.encodeWaitForEvent(gate, value: 1)
        XCTAssertThrowsError(try pass.encode(pose: skin.skeleton.restPose, slot: 0, command: next))
        pass.abandonUnsubmitted(abandoned)
        _ = try pass.encode(pose: skin.skeleton.restPose, slot: 0, command: next)
        next.commit()
        pass.abandonUnsubmitted(next)
        let blocked = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertThrowsError(try pass.encode(pose: skin.skeleton.restPose, slot: 0, command: blocked))
        gate.signaledValue = 1
        next.waitUntilCompleted()
        XCTAssertEqual(next.status, .completed)
        let third = try XCTUnwrap(queue.makeCommandBuffer())
        _ = try pass.encode(pose: skin.skeleton.restPose, slot: 0, command: third)
        pass.abandonUnsubmitted(third)
    }

    func testSharedQueueComputeMatchesSerialAcrossTwoSlots() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: HDRLightingLookupPassTests.shader, options: nil)
        let lookup = try HDRLightingLookupPass(queue: queue, kernel: XCTUnwrap(library.makeFunction(name: "writeLookup")),
                                               width: 13, height: 7, maximumTextureBytes: 728)
        let skin = try fixture()
        let deform = try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 2, budgetBytes: 904)
        let rest = skin.skeleton.restPose
        let move = try XCTUnwrap(Skeleton.Transform(translation: [1, 0, 0]))
        let posed = try XCTUnwrap(skin.skeleton.pose(localTransforms: [rest.locals[0], move]))
        let reads = try (0..<2).map { _ in try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared)) }

        func run(depth: Int) throws -> [Data] {
            var samples = [Data](), cpu = [Double](), gpu = [Double]()
            for start in stride(from: 0, to: 24, by: depth) {
                var pending = [(any MTLCommandBuffer, SkinDeformationPass.Output)]()
                for slot in 0..<depth {
                    let before = DispatchTime.now().uptimeNanoseconds
                    let index = start + slot
                    let command = try XCTUnwrap(queue.makeCommandBuffer())
                    let output = try deform.encode(pose: index.isMultiple(of: 2) ? rest : posed,
                                                   slot: slot, command: command)
                    let map = try XCTUnwrap(lookup.encode(parameters: [Float(index), 0, 0, 1], command: command))
                    let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
                    blit.copy(from: map, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                              sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: reads[slot],
                              destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
                    blit.endEncoding()
                    command.commit()
                    cpu.append(Double(DispatchTime.now().uptimeNanoseconds - before) / 1e6)
                    pending.append((command, output))
                }
                for (slot, item) in pending.enumerated() {
                    let (command, output) = item
                    command.waitUntilCompleted()
                    XCTAssertEqual(command.status, .completed)
                    XCTAssertTrue(command.gpuStartTime.isFinite && command.gpuEndTime.isFinite)
                    XCTAssertGreaterThan(command.gpuStartTime, 0)
                    // A short command can resolve to one clock tick on a virtual GPU.
                    // Never include such a batch in a timing result.
                    XCTAssertGreaterThanOrEqual(command.gpuEndTime, command.gpuStartTime)
                    gpu.append((command.gpuEndTime - command.gpuStartTime) * 1000)
                    let value = reads[slot].contents().load(as: Float16.self)
                    XCTAssertEqual(value, Float16(start + slot))
                    var sample = Data(bytes: reads[slot].contents(), count: 8)
                    sample.append(Data(bytes: output.vertices.contents(), count: output.vertices.length))
                    samples.append(sample)
                    XCTAssertNil(lookup.encode(parameters: .zero, command: command))
                }
            }
            let measuring = ProcessInfo.processInfo.environment["AEGIS_MEASURE_COMPUTE"] == "1"
            guard gpu.allSatisfy({ $0.isFinite && $0 > 0 }) else {
                if measuring { XCTFail("All 24 GPU intervals must resolve for measurement") }
                print("Compute depth", depth, "GPU timing unavailable")
                return samples
            }
            if measuring {
                XCTAssertLessThan(gpu.sorted()[22], 33.34)
            }
            print("Compute depth", depth, "24 commands, p95 ms CPU submit", cpu.sorted()[22],
                  "GPU", gpu.sorted()[22], "skin bytes", deform.logicalBufferBytes, "lookup bytes", lookup.logicalBytes)
            return samples
        }
        let serial = try run(depth: 1)
        let queued = try run(depth: 2)
        XCTAssertEqual(serial, queued)
        XCTAssertNotEqual(serial[0].dropFirst(8), serial[1].dropFirst(8))
    }

    func testOverlappedSlotsAndNonuniformPoseMatchIndependentFrames() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let skin = try fixture()
        let bind = skin.skeleton.restPose
        let quarter = Float.pi / 4
        let scaled = try XCTUnwrap(Skeleton.Transform(rotationXYZW: [0, 0, sin(quarter), cos(quarter)],
                                                       scale: [2, 1, 0.5]))
        let posed = try XCTUnwrap(skin.skeleton.pose(localTransforms: [bind.locals[0], scaled]))
        XCTAssertThrowsError(try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: Int.max, budgetBytes: Int.max)) {
            XCTAssertEqual($0 as? SkinDeformationPass.Rejection, .invalidBudget)
        }
        XCTAssertThrowsError(try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 2, budgetBytes: 903)) {
            XCTAssertEqual($0 as? SkinDeformationPass.Rejection, .invalidBudget)
        }
        let pass = try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 2, budgetBytes: 904)
        XCTAssertEqual(pass.logicalBufferBytes, 904)
        let first = try XCTUnwrap(queue.makeCommandBuffer())
        let second = try XCTUnwrap(queue.makeCommandBuffer())
        let rest = try pass.encode(pose: bind, slot: 0, command: first)
        XCTAssertThrowsError(try pass.encode(pose: posed, slot: 0, command: second)) {
            XCTAssertEqual($0 as? SkinDeformationPass.Rejection, .slotBusy)
        }
        let otherQueue = try XCTUnwrap(device.makeCommandQueue())
        let wrong = try XCTUnwrap(otherQueue.makeCommandBuffer())
        XCTAssertThrowsError(try pass.encode(pose: posed, slot: 1, command: wrong)) {
            XCTAssertEqual($0 as? SkinDeformationPass.Rejection, .wrongCommand)
        }
        let moved = try pass.encode(pose: posed, slot: 1, command: second)
        XCTAssertFalse(rest.vertices === moved.vertices)
        XCTAssertFalse(rest.tangents === moved.tangents)
        first.commit()
        second.commit()
        second.waitUntilCompleted()
        XCTAssertEqual(first.status, .completed)
        XCTAssertEqual(second.status, .completed)

        let restVertices = rest.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
        let posedVertices = moved.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
        let tangents = moved.tangents.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        for index in skin.mesh.vertices.indices {
            let source = skin.mesh.vertices[index]
            let weight = skin.influences[index].weights.y
            let a = 1 - weight
            let depth = a + weight * 0.5
            let det = a * a + 2 * weight * weight
            let x = a * source.position.x - weight * source.position.y
            let y = 2 * weight * source.position.x + a * source.position.y
            // Independent inverse transpose of the analytic 2x2 XY block plus Z scale.
            let n = simd_normalize(SIMD3<Float>(a / det, weight / det, 1 / depth))
            let t = simd_normalize(SIMD3<Float>(-weight, a, 0))
            assertVector(restVertices[index].point, SIMD4(source.position, 1))
            assertVector(restVertices[index].normal, SIMD4(source.normal, 0))
            assertVector(posedVertices[index].point, [x, y, 0, 1])
            assertVector(posedVertices[index].normal, SIMD4(n, 0))
            assertVector(posedVertices[index].texcoord, [source.uv.x, source.uv.y, 0, 0])
            assertVector(tangents[index], SIMD4(t, -1))
        }
        // A 90-degree square view at four metres maps one metre to 16 pixels.
        let id = try XCTUnwrap(SceneRenderIdentifier(rawValue: 1))
        let origin = try XCTUnwrap(WorldPosition(meters: [1_000_000, 0, 0]))
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 2,
            aspectRatio: 1, nearPlaneMeters: 1, farPlaneMeters: 9))
        let view = try XCTUnwrap(SceneRenderView(identifier: id, previousCameraPose: camera,
            currentCameraPose: camera, projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 20))
        let start = try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(origin.offset(by: [0, 0, -4])), orientation: .identity))
        let end = try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(origin.offset(by: [1, 0, -4])), orientation: .identity))
        let instance = SceneRenderInstance(identifier: id, entityIdentifier: id, meshIdentifier: id,
                                           previousPose: start, currentPose: end)
        func sample(_ vertex: SIMD4<Float>, _ alpha: Float, generation: UInt64 = 1,
                    epoch: UInt64 = 0) throws -> SceneTemporalSample {
            let key = try XCTUnwrap(TemporalHistoryFrameKey(view: id, width: 128, height: 128,
                                                          worldOrigin: origin, cameraCutEpoch: epoch))
            return try XCTUnwrap(SceneTemporalSample(frame: key,
                surface: .init(instance: id, generation: generation, primitive: 0),
                view: view, instance: instance, alpha: alpha, objectPoint: [vertex.x, vertex.y, vertex.z],
                jitter: alpha == 0 ? [-0.25, 0.25] : [0.25, -0.25]))
        }
        let point = restVertices[2].point
        let before = try sample(point, 0)
        let rigid = try sample(point, 1)
        let skinned = try sample(posedVertices[2].point, 1)
        XCTAssertEqual(before.depth, 0.84375, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(rigid.motion(from: before)).x, -16, accuracy: 0.0001)
        let motion = try XCTUnwrap(skinned.motion(from: before))
        XCTAssertEqual(motion.x, 16, accuracy: 0.0001)
        XCTAssertEqual(motion.y, 16, accuracy: 0.0001)
        XCTAssertNil(skinned.motion(from: nil))
        XCTAssertNil(skinned.motion(from: before, invalidation: .submissionFailed))
        XCTAssertNil(try sample(point, 1, generation: 2).motion(from: before))
        XCTAssertNil(try sample(point, 1, epoch: 1).motion(from: before))
        let retry = try XCTUnwrap(queue.makeCommandBuffer())
        let reused = try pass.encode(pose: posed, slot: 0, command: retry)
        XCTAssertTrue(reused.vertices === rest.vertices)
        retry.commit()
        retry.waitUntilCompleted()
        XCTAssertEqual(retry.status, .completed)
    }

    func testSingularBlendKeepsFiniteRestBasis() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let skin = try fixture()
        let reverse = try XCTUnwrap(Skeleton.Transform(rotationXYZW: [0, 0, 1, 0]))
        let pose = try XCTUnwrap(skin.skeleton.pose(localTransforms: [skin.skeleton.restPose.locals[0], reverse]))
        let pass = try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 1, budgetBytes: 4096)
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let frame = try pass.encode(pose: pose, slot: 0, command: command)
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        let vertices = frame.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
        let tangents = frame.tangents.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        assertVector(vertices[1].point, [0, 0, 0, 1])
        assertVector(vertices[1].normal, SIMD4(skin.mesh.vertices[1].normal, 0))
        assertVector(tangents[1], [0, 1, 0, -1])
    }

    func testOverflowKeepsFiniteRestVertex() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let skin = try fixture()
        let huge = Float.greatestFiniteMagnitude * 0.75
        let large = try XCTUnwrap(Skeleton.Transform(translation: [huge, 0, 0], scale: [huge, 1, 1]))
        let pose = try XCTUnwrap(skin.skeleton.pose(localTransforms: [skin.skeleton.restPose.locals[0], large]))
        let pass = try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 1, budgetBytes: 4096)
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let frame = try pass.encode(pose: pose, slot: 0, command: command)
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        let vertices = frame.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
        assertVector(vertices[2].point, SIMD4(skin.mesh.vertices[2].position, 1))
        assertVector(vertices[2].normal, SIMD4(skin.mesh.vertices[2].normal, 0))
    }
}

extension SkinDeformationPassTests {
    func testRigidTwistKeepsRadiusAndRejectsScaleBeforeAcquiringSlot() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else { throw XCTSkip("Metal unavailable") }
        let skin = try fixture()
        let linear = try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 1, budgetBytes: 4096)
        let rigid = try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 1,
                                            budgetBytes: linear.logicalBufferBytes, deformation: .rigidDualQuaternion)
        XCTAssertEqual(linear.logicalBufferBytes, rigid.logicalBufferBytes)
        func pose(_ first: Float, _ second: Float, scale: Float = 1) throws -> Skeleton.Pose {
            let parent = try XCTUnwrap(Skeleton.Transform(translation: [3,1,0],
                rotationXYZW: simd_quatf(angle: first, axis: [0,0,1]).vector))
            let child = try XCTUnwrap(Skeleton.Transform(
                rotationXYZW: simd_quatf(angle: second, axis: [0,0,1]).vector, scale: [scale,1,1]))
            return try XCTUnwrap(skin.skeleton.pose(localTransforms: [parent, child]))
        }
        func point(_ pass: SkinDeformationPass, _ value: Skeleton.Pose) throws -> SIMD4<Float> {
            let cmd = try XCTUnwrap(queue.makeCommandBuffer())
            let output = try pass.encode(pose: value, slot: 0, command: cmd)
            cmd.commit()
            cmd.waitUntilCompleted()
            XCTAssertEqual(cmd.status, .completed)
            let t = output.tangents.contents().assumingMemoryBound(to: SIMD4<Float>.self)[1]
            XCTAssertEqual(t.w, -1)
            return output.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)[1].point
        }
        let twist = try pose(0, 2 * .pi / 3)
        let axis = SIMD4<Float>(3,1,0,1)
        XCTAssertEqual(simd_distance(try point(linear, twist), axis), 0.5, accuracy: 0.0001)
        let invalid = try pose(0, 1, scale: 1.1)
        let rejected = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertThrowsError(try rigid.encode(pose: invalid, slot: 0, command: rejected)) {
            XCTAssertEqual($0 as? SkinDeformationPass.Rejection, .invalidPose)
        }
        let actual = try point(rigid, twist)
        XCTAssertEqual(simd_distance(actual, axis), 1, accuracy: 0.0001)
        assertVector(actual, [3.5, 1 + sqrt(3) / 2, 0, 1])
        // Crossing the quaternion seam must take the short arc.
        let across = try pose(100 * .pi / 180, -200 * .pi / 180)
        let palette = try XCTUnwrap(skin.palette(for: across))
        XCTAssertLessThan(simd_dot(simd_quatf(palette[0]).vector, simd_quatf(palette[1]).vector), 0)
        assertVector(try point(rigid, across), [2,1,0,1])
        assertVector(try point(rigid, skin.skeleton.restPose), [1,0,0,1])
    }
}
