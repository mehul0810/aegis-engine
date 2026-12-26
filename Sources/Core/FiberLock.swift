import simd

/// An open, tapered section of hair swept along a caller-authored path at bind time.
/// U goes around each ring. V measures distance along the centreline as a fraction
/// of the whole lock. The two seam vertices share position, normal and skin weights.
public struct FiberLock: Sendable {
    public struct Station: Sendable {
        public let center: SIMD3<Float>
        public let radius: Float

        public init?(center: SIMD3<Float>, radius: Float) {
            guard center.indices.allSatisfy({ (-10...10).contains(center[$0]) }),
                  (0.0001...0.03).contains(radius) else { return nil }
            self.center = center
            self.radius = radius
        }
    }

    public let mesh: SceneMesh
    public let sides: Int
    public let lengthMetres: Float
    public var count: Int { mesh.vertices.count / (sides + 1) }

    /// Project the unit root normal onto the first ring to place its seam.
    /// Reject abrupt turns, locally folded faces and meshes over budget.
    /// The caller owns clearance from other locks and non-neighbouring rings.
    public init?(stations: [Station], rootNormal: SIMD3<Float>, sides: Int,
                 material: SceneMesh.Material, trianglePolicy: SceneMesh.TrianglePolicy = .standard) {
        guard (2...256).contains(stations.count), (6...24).contains(sides),
              stations.count * (sides + 1) <= SceneMesh.vertexLimit,
              (stations.count - 1) * sides * 6 <= SceneMesh.indexLimit,
              (0.98...1.02).contains(simd_length_squared(rootNormal)) else { return nil }

        // Float reciprocal square root can return 1.0000001 on a principal
        // axis. Round only the final frame so the strict mesh bounds hold.
        func unit(_ v: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3<Float>(simd_normalize(SIMD3<Double>(v)))
        }
        var directions = [SIMD3<Float>]()
        var distance: [Float] = [0]
        for i in 1..<stations.count {
            let delta = stations[i].center - stations[i - 1].center
            let length = simd_length(delta)
            guard (0.00005...0.08).contains(length) else { return nil }
            let direction = delta / length
            if let prior = directions.last, simd_dot(prior, direction) <= 0 { return nil }
            directions.append(direction)
            distance.append(distance[i - 1] + length)
        }
        let total = distance[stations.count - 1]
        var tangents = [SIMD3<Float>]()
        var positions = [SIMD3<Float>]()
        var axis = rootNormal
        for i in stations.indices {
            let incoming = directions[max(0, i - 1)]
            let outgoing = directions[min(i, directions.count - 1)]
            let tangent = unit(incoming + outgoing)
            if let prior = tangents.last {
                // Parallel transport avoids a half turn at a bend or an inflection.
                let factor = simd_dot(axis, tangent) / (1 + simd_dot(prior, tangent))
                axis -= (prior + tangent) * factor
            }
            axis -= tangent * simd_dot(axis, tangent)
            guard simd_length_squared(axis) > 1e-6 else { return nil }
            axis = unit(axis)
            let across = simd_cross(tangent, axis)
            tangents.append(tangent)
            for k in 0..<sides {
                let angle = Float(k) * (2 * .pi / Float(sides))
                let radial = axis * cos(angle) + across * sin(angle)
                let point = stations[i].center + radial * stations[i].radius
                if i > 0 {
                    // A taper can hide an inside fold from the shading normals.
                    // Each lane must advance through both neighbouring planes.
                    let step = point - positions[(i - 1) * sides + k]
                    guard simd_dot(step, incoming) > 0, simd_dot(step, tangents[i - 1]) > 0,
                          simd_dot(step, tangent) > 0 else { return nil }
                }
                positions.append(point)
            }
        }

        var vertices = [SceneMesh.Vertex]()
        for i in stations.indices {
            for k in 0...sides {
                let lane = k % sides
                let point = positions[i * sides + lane]
                let radial = point - stations[i].center
                let around = unit(simd_cross(tangents[i], radial))
                let along = positions[min(i + 1, stations.count - 1) * sides + lane]
                    - positions[max(i - 1, 0) * sides + lane]
                let normal = simd_cross(around, along)
                guard simd_dot(normal, radial) > 0 else { return nil }
                let uv = SIMD2(Float(k) / Float(sides), distance[i] / total)
                vertices.append(.init(position: point, normal: unit(normal), uv: uv,
                                      tangent: material.normalMap == nil ? nil : SIMD4(around, 1)))
            }
        }

        var indices = [UInt16]()
        func appendFace(_ a: Int, _ b: Int, _ c: Int) -> Bool {
            let face = simd_cross(vertices[b].position - vertices[a].position,
                                  vertices[c].position - vertices[a].position)
            guard simd_dot(face, vertices[a].normal) > 0,
                  simd_dot(face, vertices[b].normal) > 0,
                  simd_dot(face, vertices[c].normal) > 0 else { return false }
            indices.append(contentsOf: [UInt16(a), UInt16(b), UInt16(c)])
            return true
        }
        for i in 1..<stations.count {
            for k in 0..<sides {
                let b = i * (sides + 1) + k, a = b - sides - 1
                guard appendFace(a, a + 1, b + 1), appendFace(a, b + 1, b) else { return nil }
            }
        }
        guard let part = SceneMesh.Submesh(indexRange: 0..<indices.count, material: material.handle),
              let result = SceneMesh(vertices: vertices, indices: indices, materials: [material],
                                     submeshes: [part], trianglePolicy: trianglePolicy) else { return nil }
        mesh = result
        self.sides = sides
        lengthMetres = total
    }

    /// Anchor a card on the polygon edge, including the U seam, before deformation.
    public func surface(at station: Int, around u: Float) -> FiberCard.Station? {
        guard (0..<count).contains(station), (0...1).contains(u) else { return nil }
        let offset = u * Float(sides)
        let lane = min(Int(offset), sides - 1)
        let index = station * (sides + 1) + lane
        let a = mesh.vertices[index], b = mesh.vertices[index + 1]
        let f = offset - Float(lane)
        let normal = a.normal * (1 - f) + b.normal * f
        guard simd_length_squared(normal) > 1e-6 else { return nil }
        return .init(center: a.position * (1 - f) + b.position * f, normal: simd_normalize(normal))
    }

    /// One caller-selected set of joint weights per ring, including the seam.
    public func bound(to skeleton: Skeleton, influences: [SkinBinding.Influences]) -> SkinBinding? {
        guard influences.count == count else { return nil }
        let rows = influences.flatMap { repeatElement($0, count: sides + 1) }
        return SkinBinding(skeleton: skeleton, mesh: mesh, influences: rows)
    }
}
