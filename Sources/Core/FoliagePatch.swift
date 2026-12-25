import Foundation

/// A row-major window of a caller-owned XZ planting grid. One candidate per
/// cell. Identity is the full cell coordinate within the caller's grid layer.
public struct FoliagePatch: Sendable {
    public static let recipeVersion = 1

    public struct Sample: Sendable {
        public let species: UInt64
        public let densityPermille: Int

        public init(species: UInt64, densityPermille: Int) {
            self.species = species
            self.densityPermille = densityPermille
        }
    }

    public struct Instance: Equatable, Sendable {
        public let cell: SIMD2<Int64>
        public let species: UInt64
        /// Fraction of cell spacing measured from the minimum XZ corner.
        public let offset: SIMD2<Float>
        fileprivate let rank: Int
        /// Recipe-stable rank for visual thinning across independent partitions.
        public var detailRankPermille: Int { rank }

        /// Visual tip offset only. Use total accepted elapsed time across
        /// reloads. The root and any collision proxy stay at the planted point.
        public func bend(weather: EnvironmentWeather, elapsedMilliseconds: UInt64,
                         maximumMeters: Float) -> SIMD2<Float>? {
            guard maximumMeters.isFinite, maximumMeters >= 0 else { return nil }
            let wind = SIMD2<Double>(Double(weather.windXCentimetersPerSecond),
                                     Double(weather.windZCentimetersPerSecond))
            let speed = hypot(wind.x, wind.y)
            guard speed > 0 else { return .zero }
            // Reduce before conversion so time and distant grid coordinates
            // retain sub-cell phase. One continuous gust per 64 cells / 8 s.
            let x = Double(cell.x & 63) + Double(offset.x)
            let z = Double(cell.y & 63) + Double(offset.y)
            let phase = Double(elapsedMilliseconds % 8000) / 8000 - (x + z) / 64
            let gust = 0.75 + 0.25 * sin(2 * Double.pi * phase)
            let response = wind / max(1000, speed) * gust
            return SIMD2<Float>(response) * maximumMeters
        }
    }

    public enum Failure: Error, Equatable { case invalidRecipe, invalidSample, capacity, invalidDetail }

    public let seed: UInt64
    private let planted: [Instance]

    public init(seed: UInt64, firstCell: SIMD2<Int64>, width: Int, height: Int,
                mask: [Sample], species: [UInt64], maximumInstances: Int) throws {
        guard (1...4096).contains(width), (1...4096).contains(height), width * height <= 4096,
              mask.count == width * height, (1...64).contains(species.count),
              (0...4096).contains(maximumInstances),
              !firstCell.x.addingReportingOverflow(Int64(width - 1)).overflow,
              !firstCell.y.addingReportingOverflow(Int64(height - 1)).overflow
        else { throw Failure.invalidRecipe }
        let allowed = Set(species)
        guard allowed.count == species.count else { throw Failure.invalidRecipe }
        var instances: [Instance] = []
        instances.reserveCapacity(min(maximumInstances, mask.count))
        for (index, sample) in mask.enumerated() {
            guard allowed.contains(sample.species), (0...1000).contains(sample.densityPermille)
            else { throw Failure.invalidSample }
            let cell = SIMD2(firstCell.x + Int64(index % width), firstCell.y + Int64(index / width))
            let bits = Self.mix(Self.mix(seed ^ UInt64(bitPattern: cell.x)) ^ UInt64(bitPattern: cell.y))
            guard Int(bits >> 48) * 1000 / 65536 < sample.densityPermille else { continue }
            guard instances.count < maximumInstances else { throw Failure.capacity }
            let jitter = SIMD2<Float>(Float(bits & 65535), Float((bits >> 16) & 65535))
            let offset = jitter * (0.75 / 65536) + SIMD2<Float>(repeating: 0.125)
            let rank = Int((bits >> 32) & 65535) * 1000 / 65536
            instances.append(Instance(cell: cell, species: sample.species, offset: offset, rank: rank))
        }
        self.seed = seed
        planted = instances
    }

    /// Nested subsets. Lowering detail never moves or replaces surviving plants.
    public func instances(retainingPermille: Int) throws -> [Instance] {
        guard (0...1000).contains(retainingPermille) else { throw Failure.invalidDetail }
        if retainingPermille == 1000 { return planted }
        return planted.filter { $0.rank < retainingPermille }
    }

    // SplitMix64 mixing keyed by coordinates, independent of traversal order.
    private static func mix(_ key: UInt64) -> UInt64 {
        var value = key &+ 0x9e3779b97f4a7c15
        value = (value ^ (value >> 30)) &* 0xbf58476d1ce4e5b9
        value = (value ^ (value >> 27)) &* 0x94d049bb133111eb
        return value ^ (value >> 31)
    }
}
