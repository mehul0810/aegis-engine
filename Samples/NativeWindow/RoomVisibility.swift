import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

extension RoomRoute {
    /// A two-centimetre raised facet on the front wall is removed at distance.
    func visibility(_ mesh: SceneMesh, reference: Data) async throws {
        let original = host.renderer
        defer { host.renderer = original }
        let low = SceneRenderIdentifier(rawValue: 701)!
        let hidden = SceneRenderIdentifier(rawValue: 702)!
        guard let start = stride(from: 0, to: 180, by: 3).first(where: { i in
            (i...i+2).allSatisfy { mesh.vertices[Int(mesh.indices[$0])].normal.z > 0.99 }
        }) else { throw RenderError.resources }
        let a = mesh.indices[start], b = mesh.indices[start+1], c = mesh.indices[start+2]
        let tip = UInt16(mesh.vertices.count)
        let center = (mesh.vertices[Int(a)].position + mesh.vertices[Int(b)].position + mesh.vertices[Int(c)].position) / 3
        var vertices = mesh.vertices
        vertices.append(.init(position: center + [0, 0, 0.02], normal: simd_normalize([0.5, 0, 1])))
        var indices = mesh.indices
        indices.replaceSubrange(start...start+2, with: [a,b,tip, b,c,tip, c,a,tip])
        let ranges = mesh.submeshes.compactMap { part in
            SceneMesh.Submesh(indexRange: (part.indexRange.lowerBound == 0 ? 0 : part.indexRange.lowerBound + 6)..<(part.indexRange.upperBound + 6),
                              material: part.material)
        }
        guard let high = SceneMesh(vertices: vertices, indices: indices, materials: mesh.materials, submeshes: ranges),
              let full = SceneRenderLODLevel(meshIdentifier: Self.meshID, geometricErrorMeters: 0),
              let coarse = SceneRenderLODLevel(meshIdentifier: low, geometricErrorMeters: 0.021),
              let group = SceneRenderLODGroup(identifier: Self.meshID, levels: [full, coarse]),
              let behind = Self.base.offset(by: [30, 0, 31]),
              let pose = SceneRenderPose(position: behind, orientation: .identity) else { throw RenderError.resources }
        host.renderer = try SceneSnapshotRenderer(device: original.device, color: .bgra8Unorm_srgb,
            meshes: [.init(identifier: Self.meshID, mesh: high), .init(identifier: low, mesh: mesh)],
            lodGroups: [group], sharedBudget: host.assets.ledger)
        let extra = SceneRenderInstance(identifier: hidden, entityIdentifier: hidden, meshIdentifier: Self.meshID,
                                        previousPose: pose, currentPose: pose)
        func pair(_ distance: Double) throws -> RenderSceneSnapshot {
            let view = try scene(distance: distance)
            guard let result = RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: view.views,
                instances: view.instances + [extra], budget: .init(maximumViews: 1, maximumInstances: 2, maximumLogicalBytes: 8192)!)
            else { throw RenderError.resources }
            return result
        }
        let near = try pair(7), far = try pair(24)
        let single = try scene()
        guard let index = host.renderer.makeCameraIndex(snapshot: near, viewIdentifier: SnapshotLabScene.viewID),
              let stale = host.renderer.makeCameraIndex(snapshot: single, viewIdentifier: SnapshotLabScene.viewID)
        else { throw RenderError.resources }
        let radius = vertices.reduce(Float.zero) { max($0, simd_length($1.position)) } + 0.001
        let filtered = try gpuVisible(near, radius: radius)
        let detail = try await draw(single)
        guard detail != reference, try await draw(filtered) == detail, try await draw(near) == detail else { throw RenderError.badCommand("LOD control") }
        func indexed(_ view: RenderSceneSnapshot, _ pixels: Float, _ triangles: Int, _ valid: Bool) async throws -> Data {
            try await host.draw(view, display: false, selection: .init(index: valid ? index : stale,
                error: pixels, triangles: triangles, used: valid))
        }
        guard try await indexed(near, 0, 98, true) == detail,
              try await indexed(near, 0, 98, false) == detail,
              try await indexed(near, 0, 98, true) == detail,
              try await indexed(far, 2, 96, true) == drawFarReference(far, low: low)
        else { throw RenderError.badCommand("Room LOD parity") }
        print("Room GPU and indexed culling 2 to 1, 98 to 96 triangles, stale fallback and recovery")
    }

    private func drawFarReference(_ far: RenderSceneSnapshot, low: SceneRenderIdentifier) async throws -> Data {
        let room = far.instances[0]
        let instance = SceneRenderInstance(identifier: room.identifier, entityIdentifier: room.entityIdentifier,
            meshIdentifier: low, previousPose: room.previousPose, currentPose: room.currentPose)
        guard let snapshot = RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: far.views,
            instances: [instance], budget: .init(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 4096)!)
        else { throw RenderError.resources }
        return try await draw(snapshot)
    }
}

extension RoomRoute {
    /// This fixture has an axis-aligned camera, two stationary unit-scale
    /// instances and one conservative sphere enclosing both detail levels.
    private func gpuVisible(_ pair: RenderSceneSnapshot, radius: Float) throws -> RenderSceneSnapshot {
        let queue = host.renderer.queue
        let view = pair.views[0]
        let camera = view.currentCameraPose
        guard pair.instances.count == 2, camera.orientation == .identity,
              radius.isFinite, radius > 0 else { throw RenderError.resources }
        var spheres: [SIMD4<Float>] = []
        for instance in pair.instances {
            let pose = instance.currentPose
            guard pose.scale == SIMD3<Float>(repeating: 1),
                  let delta = pose.position.relative(to: camera.position, maximumAxisOffsetMeters: 64)
            else { throw RenderError.resources }
            spheres.append(SIMD4(delta, radius))
        }
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void visible(constant float4 *spheres [[buffer(0)]],
                            constant float4 &projection [[buffer(1)]],
                            device uint *keep [[buffer(2)]], uint i [[thread_position_in_grid]]) {
            float4 s = spheres[i];
            float z = -s.z;
            float2 t = projection.xy;
            bool inside = z + s.w >= projection.z && z - s.w <= projection.w;
            keep[i] = inside && all(abs(s.xy) <= z * t + s.w * sqrt(1.0f + t * t));
        }
        """
        let device = queue.device
        let library = try device.makeLibrary(source: source, options: nil)
        guard let function = library.makeFunction(name: "visible"),
              let mask = device.makeBuffer(length: 8, options: .storageModeShared),
              let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
        else { throw RenderError.resources }
        let projection = view.projection
        let t = tan(projection.verticalFieldOfViewRadians / 2)
        var limits = SIMD4<Float>(t * projection.aspectRatio, t, projection.nearPlaneMeters, projection.farPlaneMeters)
        encoder.setComputePipelineState(try device.makeComputePipelineState(function: function))
        spheres.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        encoder.setBytes(&limits, length: 16, index: 1)
        encoder.setBuffer(mask, offset: 0, index: 2)
        encoder.dispatchThreads(.init(width: 2, height: 1, depth: 1), threadsPerThreadgroup: .init(width: 2, height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw RenderError.resources }
        let bits = mask.contents().assumingMemoryBound(to: UInt32.self)
        var instances: [SceneRenderInstance] = []
        for i in 0..<2 where bits[i] == 1 { instances.append(pair.instances[i]) }
        guard instances.count == 1, instances[0].identifier == Self.meshID,
              let result = RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: pair.views,
                instances: instances, budget: .init(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 4096)!)
        else { throw RenderError.badCommand("Room GPU visibility") }
        return result
    }
}
