/// A level, upward-facing indexed surface cooked once for a local grid.
/// Only fully supported cells survive. Reuse the result across blocker changes.
public struct NavigationFloor: Sendable {
    public let width, height: Int
    public let origin: SIMD2<Float>
    public let spacing: Float
    fileprivate let treads: [NPCNavigationGrid.Tread?]

    private typealias Point = SIMD2<Double>
    private struct Edge: Hashable {
        let a, b: Point
        var reversed: Edge { Edge(a: b, b: a) }

        // Reject ambiguous signs rather than snapping a narrow opening shut.
        // Inputs originate in Float, so the products fit comfortably in Double.
        func side(_ p: Point) -> Int {
            let u = b - a, v = p - a
            let left = u.x * v.y, right = u.y * v.x
            let error = 8 * Double.ulpOfOne * (abs(left) + abs(right))
            if left - right > error { return 1 }
            if right - left > error { return -1 }
            return 0
        }

        func enters(_ low: Point, _ high: Point) -> Bool {
            // Touching the outside of an axis-aligned cell is permitted.
            if max(a.x, b.x) <= low.x || min(a.x, b.x) >= high.x ||
                max(a.y, b.y) <= low.y || min(a.y, b.y) >= high.y { return false }
            // The segment normal is the remaining separating axis.
            let near = Point(b.y > a.y ? high.x : low.x, b.x > a.x ? low.y : high.y)
            let far = Point(b.y > a.y ? low.x : high.x, b.x > a.x ? high.y : low.y)
            return side(near) != 1 && side(far) != -1
        }
    }

    /// Coordinates and ceiling are relative to the same local origin as
    /// the collision vertices. Grid origin is the first cell centre in XZ.
    public init?(vertices: [SIMD3<Float>], indices: [UInt32], ceiling: Float,
                 width: Int, height: Int, origin: SIMD2<Float>, spacing: Float) {
        guard width > 0, height > 0, width <= WalkabilityTile.maximumCellCount / height,
              spacing.isFinite, spacing > 0, ceiling.isFinite,
              (3...SceneMesh.vertexLimit).contains(vertices.count),
              (3...SceneMesh.indexLimit).contains(indices.count), indices.count.isMultiple(of: 3),
              let floor = vertices.first?.y, floor.isFinite, floor < ceiling,
              vertices.allSatisfy({ $0.x.isFinite && $0.y == floor && $0.z.isFinite }),
              indices.allSatisfy({ $0 < UInt32(vertices.count) }) else { return nil }

        func point(_ i: Int) -> Point {
            let p = vertices[Int(indices[i])]
            return Point(Double(p.x), Double(p.z))
        }
        // Identical positions split at UV seams still describe the same edge.
        var directed = Set<Edge>()
        for i in stride(from: 0, to: indices.count, by: 3) {
            let a = point(i), b = point(i + 1), c = point(i + 2)
            let ab = Edge(a: a, b: b)
            guard ab.side(c) == -1, directed.insert(ab).inserted,
                  directed.insert(Edge(a: b, b: c)).inserted,
                  directed.insert(Edge(a: c, b: a)).inserted else { return nil }
        }
        let boundary = directed.filter { !directed.contains($0.reversed) }
        guard !boundary.isEmpty, width * height <= 1_048_576 / boundary.count else { return nil }

        func limits(_ start: Float, _ count: Int) -> [Double]? {
            let half = Double(spacing) / 2
            var result = [Double(start) - half]
            var prior = Double(start)
            guard prior.isFinite, result[0] < prior else { return nil }
            for i in 1..<count {
                let next = Double(start + Float(i) * spacing)
                let middle = (prior + next) / 2
                guard next.isFinite, prior < middle, middle < next else { return nil }
                result.append(middle)
                prior = next
            }
            guard prior + half > prior else { return nil }
            result.append(prior + half)
            return result
        }
        guard let xs = limits(origin.x, width), let zs = limits(origin.y, height) else { return nil }
        func supported(_ low: Point, _ high: Point) -> Bool {
            // With no boundary inside the cell, coverage is constant throughout
            // its interior. Count the oriented crossings of one horizontal ray.
            let centre = (low + high) / 2
            var winding = 0
            for edge in boundary {
                if edge.enters(low, high) { return false }
                if (edge.a.y > centre.y) == (edge.b.y > centre.y) { continue }
                let sign = edge.side(centre)
                if sign == 0 { return false }
                if edge.a.y < edge.b.y && sign > 0 { winding += 1 }
                if edge.a.y > edge.b.y && sign < 0 { winding -= 1 }
            }
            return winding == -1
        }
        var cells = [NPCNavigationGrid.Tread?]()
        cells.reserveCapacity(width * height)
        let tread = NPCNavigationGrid.Tread(floor: floor, ceiling: ceiling)
        for z in 0..<height {
            for x in 0..<width {
                cells.append(supported([xs[x], zs[z]], [xs[x + 1], zs[z + 1]]) ? tread : nil)
            }
        }
        self.width = width
        self.height = height
        self.origin = origin
        self.spacing = spacing
        treads = cells
    }
}

extension NPCNavigationGrid {
    /// Add the actor profile, solid walls and current reservations to a cooked floor.
    public init?(revision: UInt64, floor: NavigationFloor, actorHeight: Float, clearance: Float,
                 obstacles: [Bounds], blockers: [Cell]) {
        self.init(revision: revision, width: floor.width, height: floor.height, origin: floor.origin,
                  spacing: floor.spacing, clearance: clearance, obstacles: obstacles, blockers: blockers,
                  treads: floor.treads, actorHeight: actorHeight, maximumStep: 0)
    }
}
