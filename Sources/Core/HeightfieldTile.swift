import Foundation

/// A bounded mesh tile in a game-selected local frame. Row-major input contains
/// one extra sample outside each side. The game owns sample generation and the
/// agreement between adjacent tiles, including their shared vertical origin.
public struct HeightfieldTile: Sendable {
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
    /// and non-finite coordinates are rejected. The b-to-c diagonal belongs to
    /// the first triangle. Vertex positions use the mesh's Float coordinates.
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
