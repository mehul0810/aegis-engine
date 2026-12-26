import Foundation
import simd

/// A bounded authored bed/current tile over the existing WaterSurface wave
/// reference. Signed bed depths are metres below the shared mean surface;
/// negative nodes are dry land at mean tide. Local XZ coordinates are metres.
public struct ShorelineWaterField: Sendable {
    public static let maximumNodes = 16_384

    public struct Node: Equatable, Sendable {
        public let meanDepth: Double
        public let currentXZ: SIMD2<Double>

        public init?(meanDepth: Double, currentXZ: SIMD2<Double>) {
            guard (-12_000...12_000).contains(meanDepth), simd_length(currentXZ) <= 50 else { return nil }
            self.meanDepth = meanDepth
            self.currentXZ = currentXZ
        }
    }

    public struct BedSample: Equatable, Sendable {
        public let meanDepth: Double
        public let currentXZ: SIMD2<Double>
    }

    public struct Sample: Equatable, Sendable {
        /// At or below zero the wave surface is below the authored bed.
        public let signedDepth: Double
        /// Nil in dry land. Use the original WaterSurface force contract
        /// on a wet sample and leave terrain collisions to the physics owner.
        public let wetSurface: WaterSurface.Sample?
        /// Continuous authored shallow-water visual mask. Not wave-breaking
        /// simulation or measured foam dynamics.
        public let shoreFoamWeight: Double
    }

    private let origin: WorldPosition
    private let width: Int
    private let height: Int
    private let spacing: Double
    private let nodes: [Node]
    private let foamBandMeters: Double

    /// Shared edges must have identical authored corner depths/current nodes.
    /// origin is this tile's minimum XZ corner; its Y component is unused.
    /// Use the same WaterSurface phase anchor on adjacent field tiles.
    public init?(origin: WorldPosition, width: Int, height: Int, spacingMeters: Double,
                 nodes: [Node], foamBandMeters: Double) {
        guard (2...257).contains(width), (2...257).contains(height),
              width <= Self.maximumNodes / height, nodes.count == width * height,
              (0.01...256).contains(spacingMeters), (0.01...10).contains(foamBandMeters)
        else { return nil }
        let extent = SIMD3(Double(width - 1) * spacingMeters, 0, Double(height - 1) * spacingMeters)
        guard let end = origin.offset(by: extent),
              let step = origin.offset(by: [spacingMeters, 0, spacingMeters]),
              abs(step.meters.x - origin.meters.x - spacingMeters) <= 0.001,
              abs(step.meters.z - origin.meters.z - spacingMeters) <= 0.001,
              abs(end.meters.x - origin.meters.x - extent.x) <= 0.001,
              abs(end.meters.z - origin.meters.z - extent.z) <= 0.001 else { return nil }
        self.origin = origin
        self.width = width
        self.height = height
        spacing = spacingMeters
        // Copy the bounded window, not a larger caller-owned backing array.
        self.nodes = nodes.withUnsafeBufferPointer { Array($0) }
        self.foamBandMeters = foamBandMeters
    }

    /// Sides are named in the shared XZ world frame, with north at minimum Z.
    public enum Edge: Sendable { case north, south, east, west }

    /// Admission preflight for one full same-resolution edge. Two fields must
    /// occupy opposite sides of exactly the same XZ grid, with identical bed,
    /// current and foam policy. Use a shared WaterSurface and EnvironmentFrame
    /// separately when sampling. Mismatched candidates can be rejected before
    /// replacing a resident sector; this does not mutate either field.
    /// Cost is bounded by one edge (at most 257 nodes), with no allocations.
    public func sharesContinuousEdge(_ edge: Edge, with neighbor: Self) -> Bool {
        guard spacing == neighbor.spacing, foamBandMeters == neighbor.foamBandMeters else { return false }
        let horizontal = edge == .north || edge == .south
        let count = horizontal ? width : height
        guard count == (horizontal ? neighbor.width : neighbor.height) else { return false }

        let opposite: Edge
        switch edge {
        case .north: opposite = .south
        case .south: opposite = .north
        case .east: opposite = .west
        case .west: opposite = .east
        }
        func node(_ field: Self, _ side: Edge, _ step: Int) -> (SIMD2<Double>, Node) {
            let x: Int, z: Int
            switch side {
            case .north: (x, z) = (step, 0)
            case .south: (x, z) = (step, field.height - 1)
            case .east: (x, z) = (field.width - 1, step)
            case .west: (x, z) = (0, step)
            }
            let position = SIMD2(field.origin.meters.x + Double(x) * field.spacing,
                                 field.origin.meters.z + Double(z) * field.spacing)
            return (position, field.nodes[z * field.width + x])
        }
        var previous: Double?
        for step in 0..<count {
            let (a, sampleA) = node(self, edge, step)
            let (b, sampleB) = node(neighbor, opposite, step)
            guard a == b, sampleA == sampleB else { return false }
            // Reject a collapsed intermediate grid point, even if both tile
            // endpoints survived absolute Double rounding.
            let tangent = horizontal ? a.x : a.y
            if let previous, tangent <= previous { return false }
            previous = tangent
        }
        return true
    }

    /// Bilinear corner field, including the maximum edge of the last cell.
    /// Convex interpolation cannot exceed the authored depth/velocity bounds.
    public func bed(at point: WorldPosition) -> BedSample? {
        let x = (point.meters.x - origin.meters.x) / spacing
        let z = (point.meters.z - origin.meters.z) / spacing
        guard (0...Double(width - 1)).contains(x), (0...Double(height - 1)).contains(z) else { return nil }
        let col = min(width - 2, Int(x.rounded(.down)))
        let row = min(height - 2, Int(z.rounded(.down)))
        let fx = x - Double(col), fz = z - Double(row)
        let a = nodes[row * width + col]
        let b = nodes[row * width + col + 1]
        let c = nodes[(row + 1) * width + col]
        let d = nodes[(row + 1) * width + col + 1]

        // Preserve identical authored endpoints at exact shared tile edges.
        func lerp(_ a: Double, _ b: Double, _ f: Double) -> Double {
            if f == 0 { return a }
            if f == 1 { return b }
            return a * (1 - f) + b * f
        }
        func field(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double {
            lerp(lerp(a, b, fx), lerp(c, d, fx), fz)
        }
        let depth = field(a.meanDepth, b.meanDepth, c.meanDepth, d.meanDepth)
        var flow = SIMD2(field(a.currentXZ.x, b.currentXZ.x, c.currentXZ.x, d.currentXZ.x),
                         field(a.currentXZ.y, b.currentXZ.y, c.currentXZ.y, d.currentXZ.y))
        let speed = simd_length(flow)
        // Convex interpolation guarantees this mathematically; protect the
        // downstream strict bound against rounding at the 50 m/s boundary.
        if speed > 50 { flow *= (50 * (1 - 1e-12)) / speed }
        return BedSample(meanDepth: depth, currentXZ: flow)
    }

    /// One shared, time-consistent sample for visual height, foam and physical
    /// buoyancy. Nil means invalid/out-of-tile query; a nonnil dry sample
    /// explicitly represents valid land, not a missing generation.
    public func sample(surface: WaterSurface, at point: WorldPosition,
                       clock: EnvironmentTransition, elapsedMilliseconds: UInt64) -> Sample? {
        sample(surface: surface, at: point, frame: clock.frame(elapsedMilliseconds: elapsedMilliseconds))
    }

    public func sample(surface: WaterSurface, at point: WorldPosition, frame: EnvironmentFrame) -> Sample? {
        guard let local = bed(at: point),
              let geometry = surface.geometry(at: point, frame: frame, current: local.currentXZ) else { return nil }
        let depth = local.meanDepth + geometry.verticalOffset
        let wet = geometry.wetSample(meanDepth: local.meanDepth)
        let t = min(1, max(0, depth / foamBandMeters))
        return Sample(signedDepth: depth, wetSurface: wet,
                      shoreFoamWeight: wet == nil ? 0 : 4 * t * (1 - t))
    }
}
