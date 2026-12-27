import AegisCore
import simd

/// Offline simplification for the standard opaque compiler only. Keep an
/// indexed seam even when its endpoints happen to occupy the same position.
enum StaticMeshPlanarLOD {
    enum Failure: Error, CustomStringConvertible {
        case noEligibleFans
        var description: String {
            "No reducible planar four-triangle fans. Keep the original level."
        }
    }

    private struct Fan {
        let center: UInt16
        let ring: [UInt16]
        var diagonal: UInt32 { StaticMeshPlanarLOD.edge(ring[0], ring[2]) }
    }

    private static func edge(_ a: UInt16, _ b: UInt16) -> UInt32 {
        UInt32(min(a, b)) << 16 | UInt32(max(a, b))
    }

    static func reduce(_ mesh: SceneMesh) throws -> SceneMesh {
        // The compiler supplies a standard SceneMesh. Reject a mesh requiring
        // the relaxed triangle policy even if removal would hide the offending triangles.
        guard SceneMesh(vertices: mesh.vertices, indices: mesh.indices, materials: mesh.materials,
                        submeshes: mesh.submeshes) != nil else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        var uses = [Int](repeating: 0, count: mesh.vertices.count)
        var edges = Set<UInt32>()
        edges.reserveCapacity(mesh.indices.count)
        for i in stride(from: 0, to: mesh.indices.count, by: 3) {
            // Widen the positions before subtracting. Long collinear edges
            // can have a spurious area when their Float offsets round.
            let a = SIMD3<Double>(mesh.vertices[Int(mesh.indices[i])].position)
            let b = SIMD3<Double>(mesh.vertices[Int(mesh.indices[i + 1])].position)
            let c = SIMD3<Double>(mesh.vertices[Int(mesh.indices[i + 2])].position)
            guard simd_length_squared(simd_cross(b - a, c - a)) > 1e-10 else {
                throw GLTFStaticMeshCompilerError.invalidGeometry
            }
            for j in 0..<3 {
                let a = mesh.indices[i + j], b = mesh.indices[i + (j + 1) % 3]
                uses[Int(a)] += 1
                edges.insert(edge(a, b))
            }
        }

        var ordered = [UInt16]()
        ordered.reserveCapacity(mesh.indices.count)
        var ranges = [SceneMesh.Submesh]()
        var removed = Set<UInt16>()
        for submesh in mesh.submeshes {
            let start = ordered.count
            let end = submesh.indexRange.upperBound
            var offset = submesh.indexRange.lowerBound
            while offset < end {
                if offset + 12 <= end,
                   let fan = fan(in: mesh, at: offset, uses: uses),
                   edges.insert(fan.diagonal).inserted {
                    let r = fan.ring
                    ordered += [r[0], r[1], r[2], r[0], r[2], r[3]]
                    removed.insert(fan.center)
                    offset += 12
                } else {
                    ordered.append(contentsOf: mesh.indices[offset..<(offset + 3)])
                    offset += 3
                }
            }
            guard let range = SceneMesh.Submesh(indexRange: start..<ordered.count, material: submesh.material)
            else { throw GLTFStaticMeshCompilerError.invalidGeometry }
            ranges.append(range)
        }
        guard !removed.isEmpty else { throw Failure.noEligibleFans }

        // Compact in source order without welding attributes, reordering
        // materials, or removing unused authoring vertices.
        var remap = [UInt16](repeating: .max, count: mesh.vertices.count)
        var vertices = [SceneMesh.Vertex]()
        vertices.reserveCapacity(mesh.vertices.count - removed.count)
        for (index, vertex) in mesh.vertices.enumerated() where !removed.contains(UInt16(index)) {
            remap[index] = UInt16(vertices.count)
            vertices.append(vertex)
        }
        let indices = ordered.map { remap[Int($0)] }
        guard let result = SceneMesh(vertices: vertices, indices: indices,
                                     materials: mesh.materials, submeshes: ranges)
        else { throw GLTFStaticMeshCompilerError.invalidGeometry }
        return result
    }

    /// Four consecutive faces in one submesh must use the same centre
    /// exactly once each and consume its complete incidence list.
    private static func fan(in mesh: SceneMesh, at start: Int, uses: [Int]) -> Fan? {
        for center in mesh.indices[start..<(start + 3)] where uses[Int(center)] == 4 {
            var next = [UInt16: UInt16]()
            for base in stride(from: start, to: start + 12, by: 3) {
                guard let index = mesh.indices[base..<(base + 3)].firstIndex(of: center) else { break }
                let a = mesh.indices[base + (index - base + 1) % 3]
                let b = mesh.indices[base + (index - base + 2) % 3]
                guard next[a] == nil else { break }
                next[a] = b
            }
            // Starting at the lowest vertex ID fixes the new diagonal
            // independently of dictionary, triangle and corner order.
            guard next.count == 4, let a = next.keys.min(), let b = next[a], let c = next[b],
                  let d = next[c], next[d] == a, a != c, b != d else { continue }
            let ring = [a, b, c, d]
            let middle = mesh.vertices[Int(center)]
            let corners = ring.map { mesh.vertices[Int($0)] }
            guard corners.allSatisfy({ $0.normal == middle.normal && $0.tangent == middle.tangent }),
                  midpoint(middle, corners[0], corners[2]), midpoint(middle, corners[1], corners[3]) else {
                continue
            }
            let positions = corners.map { SIMD3<Double>($0.position) }
            let origin = SIMD3<Double>(middle.position)
            let original = simd_cross(positions[0] - origin, positions[1] - origin)
            let first = simd_cross(positions[1] - positions[0], positions[2] - positions[0])
            let last = simd_cross(positions[2] - positions[0], positions[3] - positions[0])
            guard simd_length_squared(first) > 1e-10, simd_length_squared(last) > 1e-10,
                  simd_dot(original, first) > 0, simd_dot(original, last) > 0 else { continue }
            return Fan(center: center, ring: ring)
        }
        return nil
    }

    private static func midpoint(_ m: SceneMesh.Vertex, _ a: SceneMesh.Vertex, _ b: SceneMesh.Vertex) -> Bool {
        // Just comparing a+b with 2m can lose a tiny Float addend even
        // after widening. Require recovery in both directions as well.
        func exact(_ m: Float, _ a: Float, _ b: Float) -> Bool {
            let x = Double(a), y = Double(b), sum = 2 * Double(m)
            return x + y == sum && sum - x == y && sum - y == x
        }
        return (0..<3).allSatisfy { exact(m.position[$0], a.position[$0], b.position[$0]) }
            && (0..<2).allSatisfy { exact(m.uv[$0], a.uv[$0], b.uv[$0]) }
    }
}
