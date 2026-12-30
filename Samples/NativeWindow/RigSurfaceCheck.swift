import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

/// Tabletop lab. The same six rows run from a moving seam to a free edge.
/// Hair has no cross-strand distance edges. Only the rendered ribbons have width.
private enum SurfaceStudy {
    typealias V = SIMD3<Float>
    typealias S = SecondarySurface
    static let failure = SnapshotLabSceneError.invalidFixture
    static let rows = 6, locks = 6, columns = 5
    static let hair = rows * locks, layer = rows * columns
    static let rest: [V] = {
        var points = [V]()
        for row in 0..<rows {
            for lock in 0..<locks {
                points.append([-0.065 + Float(lock)*0.009, 0.05-Float(row)*0.02, 0])
            }
        }
        for sheet in 0...1 {
            for row in 0..<rows {
                for column in 0..<columns {
                    let depth: Float = column == 2 ? 0.015 : 0
                    points.append([0.008+Float(column)*0.014, 0.05-Float(row)*0.02,
                                   depth + Float(sheet)*0.009])
                }
            }
        }
        return points
    }()

    static func grid(_ start: Int, _ width: Int, height: Int = rows) -> [UInt16] {
        var indices = [UInt16]()
        for row in 1..<height {
            for column in 1..<width {
                let a = UInt16(start + (row-1)*width + column-1), b = a + UInt16(width)
                indices += [a,b,a+1, a+1,b,b+1]
            }
        }
        return indices
    }

    static func makeSurface(contact: Bool) throws -> S {
        let triangles = grid(0,locks) + grid(hair,columns) + grid(hair+layer,columns)
        guard let local = Skeleton.Transform(),
              let rig = Skeleton(id: 81, joints: [.init(id: 0, parentIndex: nil, restLocal: local)], maximumJoints: 1),
              let mesh = SceneMesh(vertices: rest.map { .init(position: $0, normal: [0,0,1]) },
                                   indices: triangles, linearColor: [0.4,0.4,0.4]),
              let weight = SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]),
              let binding = SkinBinding(skeleton: rig, mesh: mesh, influences: Array(repeating: weight, count: rest.count)),
              let config = S.Configuration(substeps: 4, fullIterations: 8, reducedIterations: 6,
                damping: 0.93, maximumSpeed: 0.5, maximumLocalMetres: 1,
                stretchToleranceMetres: 0.0007, penetrationToleranceMetres: 0.0001)
        else { throw failure }
        var particles = [S.Particle](), edges = [S.Edge](), pairs = [S.Separation]()
        for i in rest.indices {
            let width = i < hair ? locks : columns
            let slot = i < hair ? i : (i-hair) % layer
            let pinned = slot < width
            particles.append(.init(vertex: i, pinned: pinned))
            if !pinned { edges.append(.init(i-width,i)) }
            if i < hair {
                if !pinned && slot % width > 0 { pairs.append(.init(i-1,i,minimumMetres: 0.003)) }
                continue
            }
            if slot % width > 0 { edges.append(.init(i-1,i)) }
            if pinned { continue }
            // Opposing sides of the pleat are two edges apart on one sheet.
            if slot % width == 3 { pairs.append(.init(i-2,i,minimumMetres: 0.026)) }
            if i >= hair+layer { pairs.append(.init(i-layer,i,minimumMetres: 0.007)) }
        }
        return try S(binding: binding, particles: particles, edges: edges,
                     configuration: config, separations: contact ? pairs : [])
    }

    struct Take {
        var early = [V](), points = [V]()
        var strandGap = Float.infinity, pleat = Float.infinity, spacing = Float.infinity
        var error = 0.0, penetration = 0.0
    }

    static func simulate(contact: Bool) throws -> Take {
        var surface = try makeSurface(contact: contact)
        var take = Take()
        for tick in 1...60 {
            let pulse = sin(Float(tick) * .pi / 60)
            let shift = V(0.003 * pulse,0,0)
            guard let local = Skeleton.Transform(translation: shift),
                  let pose = surface.binding.skeleton.pose(localTransforms: [local]) else { throw failure }
            let loads = rest.indices.map { i -> V in
                if i < hair {
                    let drag = 0.4 + Float(i % locks)*0.25
                    let lateral: Float = i.isMultiple(of: 2) ? 0.45 : -0.45
                    return [pulse*lateral, -9.81, pulse*drag]
                }
                let column = (i-hair) % columns
                let squeeze: Float = column < 2 ? 1 : (column > 2 ? -1 : 0)
                let inward: Float = i < hair+layer ? 0.7 : -0.7
                return [squeeze*pulse,-9.81,inward*pulse]
            }
            let report = try surface.advance(pose: pose, seconds: 1/60, accelerations: loads,
                proxies: [], detail: tick <= 30 ? .full : .reduced)
            guard report.outcome == .simulated else {
                throw RenderError.badCommand("Surface fallback at tick \(tick): \(report)")
            }
            take.error = max(take.error, report.maximumConstraintErrorMetres)
            take.penetration = max(take.penetration, report.maximumPenetrationMetres)
            let p = surface.posedPositions
            for i in surface.particles.indices where surface.particles[i].pinned {
                guard simd_distance(p[i],rest[i]+shift) < 0.000001 else { throw failure }
            }
            for row in 1..<rows {
                for lock in 1..<locks {
                    let j = row*locks + lock
                    take.strandGap = min(take.strandGap, simd_distance(p[j-1],p[j]))
                }
                let left = hair + row*columns + 1
                for i in [left,left+layer] { take.pleat = min(take.pleat, simd_distance(p[i],p[i+2])) }
                for i in (left-1)...(left+3) {
                    take.spacing = min(take.spacing, simd_distance(p[i],p[i+layer]))
                    if contact && p[i+layer].z <= p[i].z { throw failure }
                }
            }
            if tick == 12 { take.early = p }
            if tick == 36 { take.points = p }
        }
        return take
    }
}

@MainActor
func verifyRigSurfaces() throws {
    let active = try SurfaceStudy.simulate(contact: true)
    let control = try SurfaceStudy.simulate(contact: false)
    let repeatTake = try SurfaceStudy.simulate(contact: true)
    let tips = active.points[(SurfaceStudy.hair-SurfaceStudy.locks)..<SurfaceStudy.hair]
    guard active.points == repeatTake.points, active.pleat >= 0.0259, active.spacing >= 0.0069,
          active.strandGap >= 0.0029, control.strandGap < 0.0029,
          control.pleat < 0.025, control.spacing < 0.006,
          zip(tips,tips.dropFirst()).allSatisfy({ $1.z > $0.z + 0.0005 })
    else { throw RenderError.badCommand("Strand or sheet comparison failed") }
    let early = try SurfaceStudy.render(active.early)
    let current = try SurfaceStudy.render(active.points)
    let frozen = try SurfaceStudy.render(active.points, frozen: true)
    let bare = try SurfaceStudy.render(active.points, omitHair: true)
    func differences(_ other: Data) -> Int {
        var count = 0
        for i in stride(from: 0, to: current.count, by: 4) {
            if abs(Int(current[i+2]) - Int(other[i+2])) >= 3 { count += 1 }
        }
        return count
    }
    let folds = differences(frozen), strands = differences(bare)
    print("changed pixels", folds, "hair pixels", strands)
    guard folds >= 100, strands >= 100, differences(early) >= 100 else { throw SurfaceStudy.failure }
    try writeWeatherCaptures([("surface-early",early), ("surface-live",current), ("surface-frozen",frozen)], width: 640, height: 360)
    print("strand spacing", active.strandGap, "unconstrained", control.strandGap)
    print("gaps", active.pleat, active.spacing, "unconstrained", control.pleat, control.spacing,
          "edge error", active.error, "penetration", active.penetration)
}

private extension SurfaceStudy {
    static func mesh(_ points: [V], _ indices: [UInt16], color: V, frozen: [V]? = nil) throws -> SceneMesh {
        // Sum area-weighted face normals, sharing only within a sheet.
        let source = frozen ?? points
        var normals = Array(repeating: V.zero, count: points.count)
        for i in stride(from: 0, to: indices.count, by: 3) {
            let a = Int(indices[i]), b = Int(indices[i+1]), c = Int(indices[i+2])
            let n = simd_cross(source[b]-source[a], source[c]-source[a])
            normals[a] += n
            normals[b] += n
            normals[c] += n
        }
        let vertices = zip(points,normals).map { SceneMesh.Vertex(position: $0, normal: simd_normalize($1)) }
        guard let mesh = SceneMesh(vertices: vertices, indices: indices, linearColor: color) else { throw failure }
        return mesh
    }

    @MainActor
    static func render(_ points: [V], frozen: Bool = false, omitHair: Bool = false) throws -> Data {
        var meshes = [SceneRenderMesh]()
        var instances = [SceneRenderInstance]()
        let width = 640, height = 360, id = SnapshotLabScene.viewID
        guard let origin = WorldPosition(meters: .zero),
              let pose = SceneRenderPose(position: origin, orientation: .identity),
              let eye = WorldPosition(meters: [0,0,0.18]),
              let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 0.8,
                  aspectRatio: Float(width)/Float(height), nearPlaneMeters: 0.02, farPlaneMeters: 2),
              let light = SceneRenderDirectionalLight(directionTowardLight: [-0.84,0.25,0.5],
                  linearColor: [1,1,1], intensity: 3),
              let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 3, maximumLogicalBytes: 65536)
        else { throw failure }
        func add(_ mesh: SceneMesh) throws {
            guard let key = SceneRenderIdentifier(rawValue: UInt64(meshes.count+1)) else { throw failure }
            meshes.append(.init(identifier: key, mesh: mesh))
            instances.append(.init(identifier: key, entityIdentifier: key, meshIdentifier: key,
                                   previousPose: pose, currentPose: pose))
        }
        for sheet in 0...1 {
            let start = hair + sheet*layer
            // Leave the lining visible below the outer hem.
            let count = sheet == 0 ? layer : layer-columns
            let range = start..<(start+count)
            try add(mesh(Array(points[range]), grid(0,columns, height: count/columns),
                         color: sheet == 0 ? [0.12,0.16,0.22] : [0.62,0.21,0.06],
                         frozen: frozen ? Array(rest[range]) : nil))
        }
        if !omitHair {
            var vertices = [V](), indices = [UInt16]()
            for lock in 0..<locks {
                indices += grid(vertices.count,2)
                for row in 0..<rows {
                    let p = points[row*locks+lock]
                    let halfWidth = V(0.00065-Float(row)*0.00005,0,0)
                    vertices += [p-halfWidth,p+halfWidth]
                }
            }
            try add(mesh(vertices, indices, color: [0.20,0.09,0.04]))
        }
        let camera = SceneCameraPose(position: eye, orientation: .identity)
        guard let view = SceneRenderView(identifier: id, previousCameraPose: camera,
                currentCameraPose: camera, projection: projection, worldOrigin: origin,
                maximumAxisOffsetMeters: 2, directionalLight: light),
              let scene = RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
                views: [view], instances: instances, budget: budget)
        else { throw failure }
        let limits = try SnapshotLabScene.makeWeatherWorkingSet()
        let renderer = try SceneSnapshotRenderer(color: .bgra8Unorm_srgb, meshes: meshes,
            budget: limits.rendererBudget, sharedBudget: limits.sharedBudget)
        let targets = try SceneSnapshotRenderTargetSet(device: renderer.device, colorPixelFormat: .bgra8Unorm_srgb,
            width: width, height: height, allocationBudgetBytes: limits.maximumTargetAllocationBytes,
            residencyBudget: limits.targetBudget)
        let readback = try WeatherReadback(device: renderer.device, width: width, height: height)
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        _ = try renderer.encode(snapshot: scene, viewIdentifier: id, renderTargets: targets,
                                pass: targets.makeRenderPassDescriptor(), frame: frame)
        return try readback.finish(frame, texture: targets.colorTexture)
    }
}
