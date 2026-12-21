import AegisCore
import simd

/// Immutable upload for one local view. Keep off-camera triangles for secondary rays.
/// The reference uses interpolated vertex normals, not normal maps or clearcoat.
struct SceneTraceGeometry {
    static let standardLimit = 16_384
    static let extendedLimit = 32_768

    // Keep the legacy binary tree byte-identical for existing workloads.
    // Wide trees pack four children per branch except at most one partial branch.
    static func nodeCount(_ count: Int) -> Int {
        count <= standardLimit ? 2 * count - 1 : count + (count + 1) / 3
    }

    let nodes, triangles, materials: [SIMD4<Float>]
    let texels: [UInt8]

    private struct Placement {
        let mesh: SceneMesh
        let name: SceneRenderIdentifier
        let translation, scale: SIMD3<Float>
        let rotation: simd_quatf
    }

    init(meshes: [SceneRenderMesh], snapshot: RenderSceneSnapshot, view: SceneRenderView,
         opacity: [SceneRenderIdentifier: Float] = [:], extendedGeometry: Bool = false) throws {
        guard meshes.count <= 64, snapshot.instances.count <= 64 else {
            throw SceneSnapshotRendererError.invalidBudget
        }
        guard snapshot.views.contains(view) else { throw SceneSnapshotRendererError.invalidView }
        var registry = [SceneRenderIdentifier: SceneMesh]()
        for input in meshes {
            guard registry.updateValue(input.mesh, forKey: input.identifier) == nil else {
                throw SceneSnapshotRendererError.duplicateMeshIdentifier(input.identifier.rawValue)
            }
        }
        var placements = [Placement]()
        var seen = Set<SceneRenderIdentifier>()
        var count = 0, slots = 0, bytes = 0
        // SceneMesh caps each index buffer, material table and image. Sum only
        // distinct visible mesh tables, but count triangles for every instance.
        for instance in snapshot.instances.sorted(by: { $0.identifier.rawValue < $1.identifier.rawValue })
        where instance.isVisible(in: view) {
            guard instance.vertexBlend == 0 else { throw SceneSnapshotRendererError.invalidPose }
            let name = instance.meshIdentifier
            guard let mesh = registry[name] else { throw SceneSnapshotRendererError.unresolvedMesh(name.rawValue) }
            count += mesh.indices.count / 3
            if seen.insert(name).inserted {
                slots += mesh.materials.count
                for material in mesh.materials {
                    bytes += material.baseColor?.rgba.count ?? 0
                    bytes += material.metallicRoughnessMap?.rgba.count ?? 0
                }
            }
            guard count <= (extendedGeometry ? Self.extendedLimit : Self.standardLimit),
                  slots <= 128, bytes <= 32 * 1024 * 1024 else {
                throw SceneSnapshotRendererError.invalidBudget
            }
            guard let pose = instance.pose(at: snapshot.interpolationAlpha),
                  let offset = pose.localPosition(relativeTo: view.worldOrigin,
                      maximumAxisOffsetMeters: view.maximumAxisOffsetMeters) else {
                throw SceneSnapshotRendererError.invalidPose
            }
            placements.append(Placement(mesh: mesh, name: name, translation: offset, scale: pose.scale,
                                        rotation: simd_quatf(vector: pose.orientation.xyzw)))
        }
        guard count > 0 else { throw SceneSnapshotRendererError.invalidView }

        var images = [UInt8]()
        images.reserveCapacity(bytes)
        var table = [SIMD4<Float>]()
        table.reserveCapacity(slots * 4)
        var mapping = [SceneRenderIdentifier: [SceneMesh.MaterialHandle: Int]]()
        var data = [SIMD4<Float>]()
        data.reserveCapacity(count * 8)
        var leaves = [Leaf]()
        leaves.reserveCapacity(count)
        // Local numerical envelope for Float traversal, independent of absolute world extent.
        let limit = min(Float(view.maximumAxisOffsetMeters), 65_536)
        for item in placements {
            let mesh = item.mesh
            if mapping[item.name] == nil {
                var indices = [SceneMesh.MaterialHandle: Int]()
                for material in mesh.materials {
                    indices[material.handle] = table.count / 4
                    let factors = material.resolvedMetallicRoughness
                    table.append(SIMD4(material.linearColor, factors?.metallic ?? 0))
                    table.append(SIMD4(material.emissiveFactor, factors?.roughness ?? 1))
                    if let base = material.baseColor {
                        table.append([Float(images.count / 4), Float(base.width), Float(base.height), 0])
                        images.append(contentsOf: base.rgba)
                    } else { table.append([-1,0,0,0]) }
                    if let map = material.metallicRoughnessMap {
                        table.append([Float(images.count / 4), Float(map.width), Float(map.height), 0])
                        images.append(contentsOf: map.rgba)
                    } else { table.append([-1,0,0,0]) }
                }
                mapping[item.name] = indices
            }
            func position(_ v: SceneMesh.Vertex) -> SIMD3<Float> {
                item.translation + item.rotation.act(item.scale * v.position)
            }
            func normal(_ v: SceneMesh.Vertex) -> SIMD4<Float> {
                SIMD4(simd_normalize(item.rotation.act(v.normal / item.scale)), 0)
            }
            for part in mesh.submeshes {
                guard let slot = mapping[item.name]?[part.material] else {
                    throw SceneSnapshotRendererError.invalidView
                }
                for start in stride(from: part.indexRange.lowerBound, to: part.indexRange.upperBound, by: 3) {
                    let a = mesh.vertices[Int(mesh.indices[start])]
                    let b = mesh.vertices[Int(mesh.indices[start+1])]
                    let c = mesh.vertices[Int(mesh.indices[start+2])]
                    let p = position(a), q = position(b), r = position(c)
                    let low = simd_min(p, simd_min(q,r)), high = simd_max(p, simd_max(q,r))
                    guard low.min() >= -limit, high.max() <= limit,
                          simd_length_squared(simd_cross(q-p,r-p)) > 1e-16 else {
                        throw SceneSnapshotRendererError.invalidPose
                    }
                    // Preserve the primitive ordinal across BVH splits and pose changes.
                    data.append(SIMD4(p, Float(slot)))
                    data.append(SIMD4(q, Float(leaves.count + 1)))
                    data.append(SIMD4(r, opacity[item.name] ?? 1))
                    data.append(normal(a))
                    data.append(normal(b))
                    data.append(normal(c))
                    data.append([a.uv.x,a.uv.y,b.uv.x,b.uv.y])
                    data.append([c.uv.x,c.uv.y,0,0])
                    leaves.append(Leaf(low: low, high: high, triangle: leaves.count))
                }
            }
        }
        var tree = [SIMD4<Float>]()
        // At most 43,691 nodes (two rows each) plus 32,768 triangles
        // (eight rows each) fit in 5,592,416 bytes, excluding materials and texels.
        tree.reserveCapacity(2 * Self.nodeCount(count))
        Self.emit(leaves[...], wide: count > Self.standardLimit, into: &tree)
        guard tree.count == 2 * Self.nodeCount(count) else { throw SceneSnapshotRendererError.invalidBudget }
        nodes = tree
        triangles = data
        materials = table
        texels = images.isEmpty ? [0,0,0,0] : images
    }

    private struct Leaf {
        let low, high: SIMD3<Float>
        let triangle: Int
    }

    /// Depth-first escape traversal works for either fanout. Backpatch the
    /// forward escape once the last child is written. Depth is at most 15.
    private static func emit(_ leaves: ArraySlice<Leaf>, wide: Bool, into output: inout [SIMD4<Float>]) {
        var low = leaves[leaves.startIndex].low
        var high = leaves[leaves.startIndex].high
        for leaf in leaves.dropFirst() {
            low = simd_min(low, leaf.low)
            high = simd_max(high, leaf.high)
        }
        let start = output.count
        let triangle = leaves.count == 1 ? leaves[leaves.startIndex].triangle : -1
        output.append(SIMD4(low, Float(start / 2 + 1)))
        output.append(SIMD4(high, Float(triangle)))
        guard leaves.count > 1 else { return }
        let span = high - low
        let axis = span.x >= span.y && span.x >= span.z ? 0 : (span.y >= span.z ? 1 : 2)
        let sorted = leaves.sorted {
            let a = $0.low[axis] + $0.high[axis]
            let b = $1.low[axis] + $1.high[axis]
            return a == b ? $0.triangle < $1.triangle : a < b
        }
        if wide {
            // A full four-way subtree has 1 + 3k leaves. Distribute triples
            // evenly, leaving any remainder together in the smallest child.
            let children = min(sorted.count, 4)
            let extra = sorted.count - children
            let triples = extra / 3
            var cursor = 0
            for i in 0..<children {
                let groups = triples / children + (i < triples % children ? 1 : 0)
                let end = cursor + 1 + 3 * groups + (i == children - 1 ? extra % 3 : 0)
                emit(sorted[cursor..<end], wide: true, into: &output)
                cursor = end
            }
        } else {
            let middle = sorted.count / 2
            emit(sorted[..<middle], wide: false, into: &output)
            emit(sorted[middle...], wide: false, into: &output)
        }
        output[start].w = Float(output.count / 2)
    }
}
