import simd

/// Divide an axis-aligned strip without changing the size of its lots when
/// the game reserves a driveway or a building. All measurements are local.
public struct StreetFrontage: Sendable {
    public enum Front: Sendable, Equatable {
        case negativeX, positiveX, negativeZ, positiveZ

        public var outward: SIMD2<Float> {
            switch self {
            case .negativeX: [-1, 0]
            case .positiveX: [1, 0]
            case .negativeZ: [0, -1]
            case .positiveZ: [0, 1]
            }
        }
    }

    public struct Lot: Equatable, Sendable {
        /// The game supplies a unique street ID. The low half is the
        /// original slot, even when another slot is not built.
        public let id: UInt64
        public let bounds: Bounds
        public let front: Front
        public var center: SIMD2<Float> { bounds.lower + (bounds.upper - bounds.lower) * 0.5 }
        public var frontage: SIMD2<Float> {
            switch front {
            case .negativeX: [bounds.lower.x, center.y]
            case .positiveX: [bounds.upper.x, center.y]
            case .negativeZ: [center.x, bounds.lower.y]
            case .positiveZ: [center.x, bounds.upper.y]
            }
        }
    }

    public let lots: [Lot]

    /// Slots run in ascending world coordinates. A gap belongs half to
    /// each end of a slot. Closed keep-outs also reserve touching edges.
    /// This is a per-strip authoring operation, never a world extent limit.
    public init?(streetID: UInt32, strip: Bounds, front: Front, count: Int, gap: Float,
                 excluding reserved: [Bounds] = [], clearance: Float = 0) {
        guard (1...256).contains(count), reserved.count <= 4096,
              count * reserved.count <= 65_536, gap.isFinite, gap >= 0,
              clearance.isFinite, clearance >= 0 else { return nil }
        let axis = front.outward.x == 0 ? 0 : 1
        let depth = 1 - axis
        let size = strip.upper - strip.lower
        guard size.x.isFinite, size.y.isFinite, size.x > 0, size.y > 0 else { return nil }
        let pitch = (Double(strip.upper[axis]) - Double(strip.lower[axis])) / Double(count)
        guard pitch > Double(gap) else { return nil }
        let start = Double(strip.lower[axis])
        let halfGap = 0.5 * Double(gap)
        var result = [Lot]()
        result.reserveCapacity(count)
        var previous = strip.lower[axis]
        for i in 0..<count {
            var lo = strip.lower
            var hi = strip.upper
            lo[axis] = Float(start + Double(i) * pitch + halfGap)
            hi[axis] = i == count - 1 ? Float(Double(strip.upper[axis]) - halfGap)
                : Float(start + Double(i + 1) * pitch - halfGap)
            // Refuse collapsed slots and gaps rather than emitting
            // ambiguous footprints at insufficient local precision.
            guard lo[axis] >= previous, hi[axis] > lo[axis], hi[axis] <= strip.upper[axis],
                  gap == 0 || (lo[axis] > previous && hi[axis] < strip.upper[axis]) else { return nil }
            previous = hi[axis]
            let blocked = reserved.contains { obstacle in
                Double(obstacle.upper[axis]) + Double(clearance) >= Double(lo[axis])
                    && Double(obstacle.lower[axis]) - Double(clearance) <= Double(hi[axis])
                    && Double(obstacle.upper[depth]) + Double(clearance) >= Double(lo[depth])
                    && Double(obstacle.lower[depth]) - Double(clearance) <= Double(hi[depth])
            }
            if blocked { continue }
            let id = UInt64(streetID) << 32 | UInt64(i)
            result.append(Lot(id: id, bounds: Bounds(lo, hi), front: front))
        }
        lots = result
    }
}
