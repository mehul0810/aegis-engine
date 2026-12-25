import Foundation
import simd

/// A bounded mesh tile in a game-selected local frame. Row-major input contains
/// one extra sample outside each side. The game owns sample generation and the
/// agreement between adjacent tiles, including their shared vertical origin.
public struct HeightfieldTile: Sendable {
    /// The side of the fine tile adjoining a full coarser tile edge.
    public enum Edge: Sendable { case north, south, east, west }
    public struct Surface: Equatable, Sendable {
        /// Height in metres relative to the tile origin.
        public let localHeight: Double
        /// Upward geometric normal of the indexed triangle, not the smoothed shading normal.
        public let normal: SIMD3<Float>
    }

    public let origin: WorldPosition
    public let cellsX: Int
    public let cellsZ: Int
    public let spacing: SIMD2<Float>
    private let heights: [Float]
    private let baseMesh: SceneMesh
    private let transitionEdge: Edge?

    /// Samples include (cellsX + 3) columns and (cellsZ + 3) rows, with the
    /// first row and column forming the north and west halo. Rendered vertices
    /// span halo indices 1...cellsX+1 and 1...cellsZ+1. Neighboring tiles must
    /// use matching spacing and sample the same world grid, including the halo.
    /// Height samples are relative to origin.y. No engine-wide world extent is imposed.
    public init?(origin: WorldPosition, cellsX: Int, cellsZ: Int,
                 spacing: SIMD2<Float>, haloHeights: [Float]) {
        let maximumCells = SceneMesh.indexLimit / 6
        guard (1...maximumCells).contains(cellsX), (1...maximumCells).contains(cellsZ),
              cellsX * cellsZ <= maximumCells,
              (cellsX + 1) * (cellsZ + 1) <= SceneMesh.vertexLimit,
              spacing.x.isFinite, spacing.y.isFinite, spacing.x > 0, spacing.y > 0,
              (Float(cellsX) * spacing.x).isFinite, (Float(cellsZ) * spacing.y).isFinite,
              Float(cellsX) * spacing.x <= 1024, Float(cellsZ) * spacing.y <= 1024,
              haloHeights.count == (cellsX + 3) * (cellsZ + 3),
              haloHeights.allSatisfy(\.isFinite) else { return nil }
        let width = cellsX + 3
        func sample(_ x: Int, _ z: Int) -> Float { haloHeights[(z + 1) * width + x + 1] }
        var vertices: [SceneMesh.Vertex] = []
        vertices.reserveCapacity((cellsX + 1) * (cellsZ + 1))
        for z in 0...cellsZ {
            for x in 0...cellsX {
                let h = sample(x, z)
                guard (-1024...1024).contains(h),
                      let normal = HeightfieldNormal.sample(west: sample(x - 1, z), east: sample(x + 1, z),
                                                            north: sample(x, z - 1), south: sample(x, z + 1),
                                                            spacing: spacing) else { return nil }
                vertices.append(.init(position: [Float(x) * spacing.x, h, Float(z) * spacing.y],
                                      normal: normal,
                                      uv: [Float(x) / Float(cellsX), Float(z) / Float(cellsZ)]))
            }
        }
        var indices: [UInt16] = []
        indices.reserveCapacity(cellsX * cellsZ * 6)
        for z in 0..<cellsZ {
            for x in 0..<cellsX {
                let a = UInt16(z * (cellsX + 1) + x)
                let b = a + 1, c = a + UInt16(cellsX + 1), d = c + 1
                // North-east to south-west cell split across the b-to-c diagonal.
                indices.append(contentsOf: [a, c, b, b, c, d])
            }
        }
        guard let mesh = SceneMesh(vertices: vertices, indices: indices, linearColor: [1, 1, 1]) else { return nil }
        self.origin = origin
        self.cellsX = cellsX
        self.cellsZ = cellsZ
        self.spacing = spacing
        self.heights = haloHeights
        self.baseMesh = mesh
        self.transitionEdge = nil
    }

    private init(copying tile: HeightfieldTile, heights: [Float], mesh: SceneMesh, edge: Edge) {
        origin = tile.origin
        cellsX = tile.cellsX
        cellsZ = tile.cellsZ
        spacing = tile.spacing
        self.heights = heights
        baseMesh = mesh
        transitionEdge = edge
    }

    /// Returns a new fine tile with one edge stitched to an unmodified coarse tile.
    /// Both axes use a 2:1 spacing ratio and the whole edge must be adjacent,
    /// aligned and share exact heights at the coarse vertices. Origins use the
    /// same Y reference. Boundary vertices at odd fine indices are removed from
    /// the index buffer. Endpoint shading normals come from the coarse tile, so
    /// interpolation follows the same single coarse edge. No corner joining or
    /// second transition is supported by this operation.
    public func transitioning(edge: Edge, toCoarser coarse: HeightfieldTile) -> HeightfieldTile? {
        guard transitionEdge == nil, coarse.transitionEdge == nil,
              spacing.x * 2 == coarse.spacing.x, spacing.y * 2 == coarse.spacing.y,
              origin.meters.y == coarse.origin.meters.y else { return nil }
        let horizontal = edge == .north || edge == .south
        let fineCount = horizontal ? cellsX : cellsZ
        let coarseCount = horizontal ? coarse.cellsX : coarse.cellsZ
        guard fineCount.isMultiple(of: 2), coarseCount * 2 == fineCount else { return nil }

        func hasRepresentableGrid(_ tile: HeightfieldTile) -> Bool {
            func axis(_ start: Double, _ count: Int, _ step: Float) -> Bool {
                var previous = start
                for index in 1...count {
                    let world = start + Double(Float(index) * step)
                    guard world.isFinite, world > previous else { return false }
                    previous = world
                }
                return true
            }
            return axis(tile.origin.meters.x, tile.cellsX, tile.spacing.x)
                && axis(tile.origin.meters.z, tile.cellsZ, tile.spacing.y)
        }
        // Both axes must retain distinct grid coordinates on both tiles. Checking
        // only the seam direction could accept collapsed perpendicular extents.
        guard hasRepresentableGrid(self), hasRepresentableGrid(coarse) else { return nil }

        func point(_ tile: HeightfieldTile, _ edge: Edge, _ step: Int) -> (x: Int, z: Int) {
            switch edge {
            case .north: (step, 0)
            case .south: (step, tile.cellsZ)
            case .west: (0, step)
            case .east: (tile.cellsX, step)
            }
        }
        let opposite: Edge
        switch edge {
        case .north: opposite = .south
        case .south: opposite = .north
        case .east: opposite = .west
        case .west: opposite = .east
        }
        func vertexIndex(_ tile: HeightfieldTile, _ point: (x: Int, z: Int)) -> Int {
            point.z * (tile.cellsX + 1) + point.x
        }
        func worldXZ(_ tile: HeightfieldTile, _ point: (x: Int, z: Int)) -> SIMD2<Double> {
            let vertex = tile.baseMesh.vertices[vertexIndex(tile, point)]
            return [tile.origin.meters.x + Double(vertex.position.x),
                    tile.origin.meters.z + Double(vertex.position.z)]
        }
        // Comparing absolute vertex positions catches both bad adjacency and
        // unrepresentable world increments at very large magnitudes.
        var previous: Double?
        for step in 0...fineCount {
            let finePoint = point(self, edge, step)
            let fineWorld = worldXZ(self, finePoint)
            let coordinate = horizontal ? fineWorld.x : fineWorld.y
            guard fineWorld.x.isFinite, fineWorld.y.isFinite,
                  previous.map({ coordinate > $0 }) ?? true else { return nil }
            previous = coordinate
            if step.isMultiple(of: 2) {
                let coarsePoint = point(coarse, opposite, step / 2)
                let coarseVertex = coarse.baseMesh.vertices[vertexIndex(coarse, coarsePoint)]
                let fineVertex = baseMesh.vertices[vertexIndex(self, finePoint)]
                guard worldXZ(coarse, coarsePoint) == fineWorld,
                      coarseVertex.position.y == fineVertex.position.y else { return nil }
            }
        }

        var vertices = baseMesh.vertices
        var adjustedHeights = heights
        let haloWidth = cellsX + 3
        for step in 0...fineCount {
            let finePoint = point(self, edge, step)
            let index = vertexIndex(self, finePoint)
            let old = vertices[index]
            let first = coarse.baseMesh.vertices[vertexIndex(coarse, point(coarse, opposite, step / 2))]
            let height: Float
            let normal: SIMD3<Float>
            if step.isMultiple(of: 2) {
                height = first.position.y
                normal = first.normal
            } else {
                let next = coarse.baseMesh.vertices[vertexIndex(coarse, point(coarse, opposite, step / 2 + 1))]
                height = (first.position.y + next.position.y) * 0.5
                // This vertex is deliberately unindexed. Its attributes are
                // nevertheless finite and describe the coarse edge midpoint.
                let sum = SIMD3<Double>(first.normal) + SIMD3<Double>(next.normal)
                let length = sqrt(sum.x * sum.x + sum.y * sum.y + sum.z * sum.z)
                normal = length > 0 ? SIMD3<Float>(sum / length) : first.normal
            }
            vertices[index] = .init(position: [old.position.x, height, old.position.z], normal: normal, uv: old.uv)
            adjustedHeights[(finePoint.z + 1) * haloWidth + finePoint.x + 1] = height
        }
        var indices: [UInt16] = []
        indices.reserveCapacity(baseMesh.indices.count)
        for z in 0..<cellsZ {
            for x in 0..<cellsX {
                let onTransition: Bool
                switch edge {
                case .north: onTransition = z == 0
                case .south: onTransition = z == cellsZ - 1
                case .west: onTransition = x == 0
                case .east: onTransition = x == cellsX - 1
                }
                if onTransition { continue }
                let a = UInt16(z * (cellsX + 1) + x), b = a + 1
                let c = a + UInt16(cellsX + 1), d = c + 1
                indices.append(contentsOf: [a, c, b, b, c, d])
            }
        }
        for start in stride(from: 0, to: fineCount, by: 2) {
            for triangle in transitionTriangles(edge: edge, start: start) {
                indices.append(contentsOf: triangle.map { UInt16(vertexIndex(self, $0)) })
            }
        }
        guard let mesh = SceneMesh(vertices: vertices, indices: indices, linearColor: [1, 1, 1]) else { return nil }
        return HeightfieldTile(copying: self, heights: adjustedHeights, mesh: mesh, edge: edge)
    }

    private typealias GridPoint = (x: Int, z: Int)

    /// Three triangles cover two cells while omitting the odd boundary vertex.
    private func transitionTriangles(edge: Edge, start: Int) -> [[GridPoint]] {
        func boundary(_ t: Int) -> GridPoint {
            switch edge {
            case .north: (t, 0)
            case .south: (t, cellsZ)
            case .west: (0, t)
            case .east: (cellsX, t)
            }
        }
        func interior(_ t: Int) -> GridPoint {
            switch edge {
            case .north: (t, 1)
            case .south: (t, cellsZ - 1)
            case .west: (1, t)
            case .east: (cellsX - 1, t)
            }
        }
        let a = boundary(start), b = boundary(start + 2)
        let p = interior(start), q = interior(start + 1), r = interior(start + 2)
        return [[a, q, p], [a, b, q], [b, r, q]].map { triangle in
            let a = triangle[0], b = triangle[1], c = triangle[2]
            let upward = (b.z - a.z) * (c.x - a.x) - (b.x - a.x) * (c.z - a.z)
            return upward > 0 ? triangle : [a, c, b]
        }
    }

    /// Inspect the indexed faces, including the one a centre query can miss.
    /// A transition strip has different topology and cannot use this mapping.
    func navigationSupport(maximumGrade: Float, actorHeight: Float, ceiling: Float, clearance: Float)
        -> (treads: [NPCNavigationGrid.Tread?], level: [Bool])? {
        guard transitionEdge == nil, spacing.x == spacing.y,
              cellsX <= WalkabilityTile.maximumCellCount / cellsZ else { return nil }
        var treads = [NPCNavigationGrid.Tread?]()
        var level = [Bool]()
        let grade = Double(maximumGrade)
        let margin = Double(clearance)
        for z in 0..<cellsZ {
            for x in 0..<cellsX {
                let centre = spacing / 2 + SIMD2(Float(x), Float(z)) * spacing
                let cx = Double(centre.x), cz = Double(centre.y)
                guard cx - Double(Float(x) * spacing.x) > margin,
                      Double(Float(x + 1) * spacing.x) - cx > margin,
                      cz - Double(Float(z) * spacing.y) > margin,
                      Double(Float(z + 1) * spacing.y) - cz > margin,
                      let support = surface(localX: cx, localZ: cz) else { return nil }
                let start = (z * cellsX + x) * 6
                func vertex(_ offset: Int) -> SIMD3<Double> {
                    SIMD3<Double>(baseMesh.vertices[Int(baseMesh.indices[start + offset])].position)
                }
                var usable = true
                var flat = true
                for i in [0, 3] {
                    let a = vertex(i), b = vertex(i + 1), c = vertex(i + 2)
                    let n = simd_cross(b - a, c - a)
                    let peak = max(a.y, b.y, c.y)
                    if n.y <= 0 || n.x * n.x + n.z * n.z > grade * grade * n.y * n.y ||
                        Double(ceiling) - peak < Double(actorHeight) { usable = false }
                    if n.x != 0 || n.z != 0 { flat = false }
                }
                treads.append(usable ? .init(floor: Float(support.localHeight), ceiling: ceiling) : nil)
                level.append(flat)
            }
        }
        return (treads, level)
    }

    /// Produces a single-material mesh in coordinates relative to `origin`.
    /// Rendering smooths halo-derived vertex normals across triangles. Collision
    /// and navigation can use `surface` for the geometric triangle normal instead.
    public func mesh(linearColor: SIMD3<Float>,
                     metallicRoughness: SceneMesh.MetallicRoughness? = nil) -> SceneMesh? {
        SceneMesh(vertices: baseMesh.vertices, indices: baseMesh.indices, linearColor: linearColor,
                  metallicRoughness: metallicRoughness)
    }

    /// Query a tile-local X/Z point. Exact outer edges are included; out-of-range
    /// and non-finite coordinates are rejected. In untransitioned cells, the
    /// b-to-c diagonal belongs to the first triangle. A transitioned strip uses
    /// its emitted triangles. Vertex positions use the mesh's Float coordinates.
    public func surface(localX: Double, localZ: Double) -> Surface? {
        func coordinate(_ index: Int, _ axisSpacing: Float) -> Double { Double(Float(index) * axisSpacing) }
        func cell(_ value: Double, _ count: Int, _ axisSpacing: Float) -> Int? {
            guard value.isFinite, value >= 0, value <= coordinate(count, axisSpacing) else { return nil }
            var lower = 0, upper = count
            while upper - lower > 1 {
                let middle = (lower + upper) / 2
                if coordinate(middle, axisSpacing) <= value { lower = middle } else { upper = middle }
            }
            return lower
        }
        guard let x = cell(localX, cellsX, spacing.x), let z = cell(localZ, cellsZ, spacing.y) else { return nil }
        let x0 = coordinate(x, spacing.x), x1 = coordinate(x + 1, spacing.x)
        let z0 = coordinate(z, spacing.y), z1 = coordinate(z + 1, spacing.y)
        let dx = x1 - x0, dz = z1 - z0
        guard dx > 0, dz > 0 else { return nil }
        if let edge = transitionEdge {
            let transitionCell: Bool
            let tangentCell: Int
            switch edge {
            case .north: transitionCell = z == 0; tangentCell = x
            case .south: transitionCell = z == cellsZ - 1; tangentCell = x
            case .west: transitionCell = x == 0; tangentCell = z
            case .east: transitionCell = x == cellsX - 1; tangentCell = z
            }
            if transitionCell {
                for triangle in transitionTriangles(edge: edge, start: tangentCell / 2 * 2) {
                    func vertex(_ p: GridPoint) -> SIMD3<Float> {
                        baseMesh.vertices[p.z * (cellsX + 1) + p.x].position
                    }
                    let a = vertex(triangle[0]), b = vertex(triangle[1]), c = vertex(triangle[2])
                    let bx = Double(b.x) - Double(a.x), bz = Double(b.z) - Double(a.z)
                    let cx = Double(c.x) - Double(a.x), cz = Double(c.z) - Double(a.z)
                    let px = localX - Double(a.x), pz = localZ - Double(a.z)
                    let determinant = bx * cz - bz * cx
                    guard determinant.isFinite, determinant != 0 else { return nil }
                    let u = (px * cz - pz * cx) / determinant
                    let v = (bx * pz - bz * px) / determinant
                    guard u >= -1e-12, v >= -1e-12, u + v <= 1 + 1e-12 else { continue }
                    let by = Double(b.y) - Double(a.y), cy = Double(c.y) - Double(a.y)
                    let height = Double(a.y) + u * by + v * cy
                    let sx = (by * cz - cy * bz) / determinant
                    let sz = (bx * cy - cx * by) / determinant
                    let length = sqrt(sx * sx + 1 + sz * sz)
                    guard height.isFinite, length.isFinite, length > 0 else { return nil }
                    return Surface(localHeight: height,
                                   normal: [Float(-sx / length), Float(1 / length), Float(-sz / length)])
                }
                return nil
            }
        }
        let u = (localX - x0) / dx, v = (localZ - z0) / dz
        let width = cellsX + 3
        func h(_ x: Int, _ z: Int) -> Double { Double(heights[(z + 1) * width + x + 1]) }
        let a = h(x, z), b = h(x + 1, z), c = h(x, z + 1), d = h(x + 1, z + 1)
        let height: Double, slopeX: Double, slopeZ: Double
        if u + v <= 1 {
            height = a + u * (b - a) + v * (c - a)
            slopeX = (b - a) / dx
            slopeZ = (c - a) / dz
        } else {
            height = d + (1 - u) * (c - d) + (1 - v) * (b - d)
            slopeX = (d - c) / dx
            slopeZ = (d - b) / dz
        }
        let length = sqrt(slopeX * slopeX + 1 + slopeZ * slopeZ)
        guard height.isFinite, length.isFinite, length > 0 else { return nil }
        return Surface(localHeight: height,
                       normal: [Float(-slopeX / length), Float(1 / length), Float(-slopeZ / length)])
    }
}

extension HeightfieldTile {
    /// CPU comparison of the emitted border polylines, suitable for a
    /// consumer's streamed-tile admission check. Tolerances are game-owned.
    public struct SeamReport: Equatable, Sendable {
        public let comparedVertices: Int
        public let maximumHeightDifference: Double
        /// Maximum Euclidean difference between emitted unit shading normals.
        public let maximumNormalDifference: Double
    }

    /// Compare one complete boundary against the neighbor's opposite boundary.
    /// Reject partial adjacency, gaps, collapsed world coordinates and unmatched
    /// topology (including a fine edge before its 2:1 stitch). Height differences
    /// are measured relative to this tile's origin, not rounded absolute heights.
    /// This is not a GPU crack, collider or navigation qualification.
    public func seam(across edge: Edge, to neighbor: HeightfieldTile) -> SeamReport? {
        let opposite: Edge
        switch edge {
        case .north: opposite = .south
        case .south: opposite = .north
        case .west: opposite = .east
        case .east: opposite = .west
        }
        let horizontal = edge == .north || edge == .south

        // The stitched edge has no indexed odd boundary vertices. Comparing
        // those unused attributes would incorrectly reject a valid transition.
        func layout(_ tile: HeightfieldTile, _ side: Edge) -> (count: Int, step: Int) {
            let count = horizontal ? tile.cellsX : tile.cellsZ
            return (count, tile.transitionEdge == side ? 2 : 1)
        }
        func vertex(_ tile: HeightfieldTile, _ side: Edge, _ t: Int) -> SceneMesh.Vertex {
            let point: (x: Int, z: Int)
            switch side {
            case .north: point = (t, 0)
            case .south: point = (t, tile.cellsZ)
            case .west: point = (0, t)
            case .east: point = (tile.cellsX, t)
            }
            return tile.baseMesh.vertices[point.z * (tile.cellsX + 1) + point.x]
        }
        func hasRepresentableExtent(_ tile: HeightfieldTile) -> Bool {
            let x = tile.origin.meters.x + Double(Float(tile.cellsX) * tile.spacing.x)
            let z = tile.origin.meters.z + Double(Float(tile.cellsZ) * tile.spacing.y)
            return x.isFinite && z.isFinite && x > tile.origin.meters.x && z > tile.origin.meters.z
        }

        let a = layout(self, edge), b = layout(neighbor, opposite)
        guard a.count.isMultiple(of: a.step), b.count.isMultiple(of: b.step),
              a.count / a.step == b.count / b.step,
              hasRepresentableExtent(self), hasRepresentableExtent(neighbor) else { return nil }
        let delta = neighbor.origin.meters - origin.meters
        guard delta.x.isFinite, delta.y.isFinite, delta.z.isFinite else { return nil }
        let intervals = a.count / a.step
        var last: Double?
        var heightError: Double = 0, normalError: Double = 0
        for index in 0...intervals {
            let first = vertex(self, edge, index * a.step)
            let second = vertex(neighbor, opposite, index * b.step)
            let local = SIMD3<Double>(first.position)
            let other = delta + SIMD3<Double>(second.position)
            guard local.x == other.x, local.z == other.z, other.y.isFinite else { return nil }
            let worldTangent = horizontal ? origin.meters.x + local.x : origin.meters.z + local.z
            guard worldTangent.isFinite, last.map({ worldTangent > $0 }) ?? true else { return nil }
            last = worldTangent
            let height = abs(local.y - other.y)
            let normal = simd_length(SIMD3<Double>(first.normal) - SIMD3<Double>(second.normal))
            guard height.isFinite, normal.isFinite else { return nil }
            heightError = max(heightError, height)
            normalError = max(normalError, normal)
        }
        return SeamReport(comparedVertices: intervals + 1, maximumHeightDifference: heightError,
                          maximumNormalDifference: normalError)
    }
}
