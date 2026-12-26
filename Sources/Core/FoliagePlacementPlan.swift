import Foundation

/// Bounded terrain-anchored vegetation controls suitable for a single
/// admitted sector generation. Planting uses FoliagePatch's stable recipe;
/// the game owns its meshes, rendering, streaming and collision resources.
public struct FoliagePlacementPlan: Sendable {
    public enum Failure: Error, Equatable {
        case invalidConfiguration, invalidGround, missingSpecies, unrepresentableRoot, proxyCapacity
    }

    public struct Identity: Hashable, Sendable {
        public let layer: UInt64
        public let cell: SIMD2<Int64>
    }

    public struct ProxyShape: Equatable, Sendable {
        public let radius: Double
        public let height: Double

        public init?(radius: Double, height: Double) {
            guard (0.01...32).contains(radius), (0.01...128).contains(height) else { return nil }
            self.radius = radius
            self.height = height
        }
    }

    public struct Species: Equatable, Sendable {
        public let id: UInt64
        public let nearMesh: UInt64
        public let canopyMesh: UInt64?
        public let billboardMesh: UInt64?
        public let maximumBendMeters: Float
        public let proxy: ProxyShape?

        public init?(id: UInt64, nearMesh: UInt64, canopyMesh: UInt64?, billboardMesh: UInt64?,
                     maximumBendMeters: Float, proxy: ProxyShape?) {
            guard id != 0, nearMesh != 0, canopyMesh != 0, billboardMesh != 0,
                  (0...32).contains(maximumBendMeters) else { return nil }
            self.id = id
            self.nearMesh = nearMesh
            self.canopyMesh = canopyMesh
            self.billboardMesh = billboardMesh
            self.maximumBendMeters = maximumBendMeters
            self.proxy = proxy
        }
    }

    public struct Policy: Sendable {
        public let nearDistance: Double
        public let canopyDistance: Double
        public let fadeDistance: Double
        public let fadeWidth: Double
        public let collisionDistance: Double
        public let retainingPermille: Int
        public let maximumDraws: Int
        public let maximumProxies: Int

        /// Distances in horizontal metres. Adjacent visual transition bands
        /// must not overlap. Draws count representations, including crossfades.
        public init?(nearDistance: Double, canopyDistance: Double, fadeDistance: Double,
                     fadeWidth: Double, collisionDistance: Double, retainingPermille: Int,
                     maximumDraws: Int, maximumProxies: Int) {
            guard (0.01...65_536).contains(fadeDistance), (0.01...fadeDistance).contains(nearDistance),
                  (nearDistance...fadeDistance).contains(canopyDistance),
                  (0.01...32).contains(fadeWidth), nearDistance > fadeWidth,
                  canopyDistance - nearDistance > 2 * fadeWidth,
                  fadeDistance - canopyDistance > 2 * fadeWidth,
                  (0...65_536).contains(collisionDistance), (0...1000).contains(retainingPermille),
                  (0...8192).contains(maximumDraws), (0...4096).contains(maximumProxies)
            else { return nil }
            self.nearDistance = nearDistance
            self.canopyDistance = canopyDistance
            self.fadeDistance = fadeDistance
            self.fadeWidth = fadeWidth
            self.collisionDistance = collisionDistance
            self.retainingPermille = retainingPermille
            self.maximumDraws = maximumDraws
            self.maximumProxies = maximumProxies
        }
    }

    public struct Draw: Equatable, Sendable {
        public let identity: Identity
        public let mesh: UInt64
        public let root: WorldPosition
        /// Complementary weights for a consumer's stable dither/crossfade.
        public let weight: Float
        public let bendXZ: SIMD2<Float>
    }

    public struct CollisionProxy: Equatable, Sendable {
        public let identity: Identity
        /// The collision shape is fixed at the planted root, not bent by wind.
        public let root: WorldPosition
        public let shape: ProxyShape
    }

    public struct Selection: Equatable, Sendable {
        public let draws: [Draw]
        public let proxies: [CollisionProxy]
    }

    private struct Entry: Sendable {
        let identity: Identity
        let instance: FoliagePatch.Instance
        let species: Species
        let root: WorldPosition
    }

    private let entries: [Entry]
    public var instanceCount: Int { entries.count }

    /// ReferenceCell identifies the minimum corner of the cell whose ground
    /// datum is anchor. Integer differences are checked before conversion:
    /// distant absolute cell IDs are never converted to local Float positions.
    /// Ground samples are relative metre heights on the same admitted terrain
    /// generation. An invalid candidate aborts the complete patch preparation.
    public init(patch: FoliagePatch, layer: UInt64, referenceCell: SIMD2<Int64>,
                anchor: WorldPosition, spacingMeters: Double, species: [Species],
                groundHeight: (SIMD2<Double>) -> Double?) throws {
        guard layer != 0, (0.01...64).contains(spacingMeters), (1...64).contains(species.count),
              Set(species.map(\.id)).count == species.count else { throw Failure.invalidConfiguration }
        let byID = Dictionary(uniqueKeysWithValues: species.map { ($0.id, $0) })
        let plants = try patch.instances(retainingPermille: 1000)
        var staged = [Entry]()
        staged.reserveCapacity(plants.count)
        for plant in plants {
            guard let profile = byID[plant.species] else { throw Failure.missingSpecies }
            let x = plant.cell.x.subtractingReportingOverflow(referenceCell.x)
            let z = plant.cell.y.subtractingReportingOverflow(referenceCell.y)
            guard !x.overflow, !z.overflow, (-4096...4096).contains(x.partialValue),
                  (-4096...4096).contains(z.partialValue) else { throw Failure.unrepresentableRoot }
            let local = (SIMD2<Double>(Double(x.partialValue), Double(z.partialValue))
                + SIMD2<Double>(plant.offset)) * spacingMeters
            guard let height = groundHeight(local), (-65_536...65_536).contains(height)
            else { throw Failure.invalidGround }
            let offset = SIMD3<Double>(local.x, height, local.y)
            guard let root = anchor.offset(by: offset) else { throw Failure.unrepresentableRoot }
            let roundTrip = root.meters - anchor.meters - offset
            guard (0..<3).allSatisfy({ abs(roundTrip[$0]) <= 0.001 })
            else { throw Failure.unrepresentableRoot }
            staged.append(Entry(identity: Identity(layer: layer, cell: plant.cell), instance: plant,
                                species: profile, root: root))
        }
        entries = staged
    }

    private init(entries: [Entry]) {
        self.entries = entries
    }

    /// Prepare one bounded active selection roster from already admitted
    /// sector/layer plans. Call at the resident-window change boundary,
    /// not per draw. All plants share the same global draw/proxy budget,
    /// rather than giving each patch the full budget independently. A
    /// duplicate identity (such as old/new generations submitted together)
    /// rejects the candidate before replacing the current roster.
    public static func merging(_ plans: [FoliagePlacementPlan], maximumInstances: Int = 4096) throws -> Self {
        guard plans.count <= 64, (0...4096).contains(maximumInstances) else {
            throw Failure.invalidConfiguration
        }
        var total = 0
        for plan in plans {
            guard plan.entries.count <= maximumInstances - total else { throw Failure.invalidConfiguration }
            total += plan.entries.count
        }
        var staged: [Entry] = []
        staged.reserveCapacity(total)
        var identities = Set<Identity>()
        identities.reserveCapacity(total)
        for plan in plans {
            for entry in plan.entries {
                guard identities.insert(entry.identity).inserted else { throw Failure.invalidConfiguration }
                staged.append(entry)
            }
        }
        // Match single-patch row-major traversal within each layer; results
        // and proxy order do not depend on asynchronous load completion order.
        staged.sort {
            let a = $0.identity, b = $1.identity
            if a.layer != b.layer { return a.layer < b.layer }
            if a.cell.y != b.cell.y { return a.cell.y < b.cell.y }
            return a.cell.x < b.cell.x
        }
        return Self(entries: staged)
    }

    /// Select on the caller's local actor/camera frame. Visual thinning and
    /// draw pressure never drop a near collision proxy: an undersized proxy
    /// budget refuses the entire selection instead of silently changing gameplay.
    public func select(viewer: WorldPosition, collisionObserver: WorldPosition?, policy: Policy,
                       weather: EnvironmentWeather, elapsedMilliseconds: UInt64) throws -> Selection {
        func distance(_ root: WorldPosition, _ observer: WorldPosition) -> Double {
            let delta = root.meters - observer.meters
            return hypot(delta.x, delta.z)
        }

        var proxies = [CollisionProxy]()
        if let collisionObserver {
            for entry in entries {
                guard let shape = entry.species.proxy,
                      distance(entry.root, collisionObserver) <= policy.collisionDistance else { continue }
                guard proxies.count < policy.maximumProxies else { throw Failure.proxyCapacity }
                proxies.append(CollisionProxy(identity: entry.identity, root: entry.root, shape: shape))
            }
        }
        var candidates: [(Int, Double)] = []
        if policy.maximumDraws > 0 {
            for (index, entry) in entries.enumerated() where entry.instance.detailRankPermille < policy.retainingPermille {
                let d = distance(entry.root, viewer)
                if d < policy.fadeDistance { candidates.append((index, d)) }
            }
        }
        // Stable, bounded nearest-first pressure admission; crossfade entries
        // are emitted adjacent, with a single dominant mesh fallback if needed.
        candidates.sort { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            let a = entries[lhs.0].identity, b = entries[rhs.0].identity
            if a.layer != b.layer { return a.layer < b.layer }
            return a.cell.x == b.cell.x ? a.cell.y < b.cell.y : a.cell.x < b.cell.x
        }
        var draws = [Draw]()
        draws.reserveCapacity(min(policy.maximumDraws, candidates.count * 2))
        for (index, d) in candidates {
            let remaining = policy.maximumDraws - draws.count
            guard remaining > 0 else { break }
            let entry = entries[index]
            let species = entry.species
            let mid = species.canopyMesh ?? species.nearMesh
            let far = species.billboardMesh ?? mid
            let first: UInt64, second: UInt64
            let blend: Double
            if d <= policy.nearDistance + policy.fadeWidth {
                first = species.nearMesh
                second = mid
                blend = min(1, max(0, (d - policy.nearDistance + policy.fadeWidth) / (2 * policy.fadeWidth)))
            } else {
                first = mid
                second = far
                blend = min(1, max(0, (d - policy.canopyDistance + policy.fadeWidth) / (2 * policy.fadeWidth)))
            }
            let opacity = Float(min(1, max(0, (policy.fadeDistance - d) / policy.fadeWidth)))
            guard let bend = entry.instance.bend(weather: weather, elapsedMilliseconds: elapsedMilliseconds,
                                                  maximumMeters: species.maximumBendMeters) else {
                throw Failure.invalidConfiguration
            }
            func append(_ mesh: UInt64, _ weight: Float) {
                if weight > 0 {
                    draws.append(Draw(identity: entry.identity, mesh: mesh, root: entry.root,
                                      weight: weight, bendXZ: bend))
                }
            }
            let t = Float(blend)
            if first == second || remaining == 1 {
                append(t < 0.5 ? first : second, opacity)
            } else {
                append(first, opacity * (1 - t))
                append(second, opacity * t)
            }
        }
        return Selection(draws: draws, proxies: proxies)
    }
}
