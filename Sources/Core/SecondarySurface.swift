import simd

/// Optional character-local pinned distance constraints for authored hair
/// guides or garment patches. SkinBinding owns the rig and pin targets. The
/// game owns topology, collision proxies, wind, rendering and actor budgets.
public struct SecondarySurface: Sendable {
    public struct Particle: Sendable {
        public let vertex: Int
        public let pinned: Bool

        public init(vertex: Int, pinned: Bool) {
            self.vertex = vertex
            self.pinned = pinned
        }
    }

    public struct Edge: Sendable {
        /// Particle-table indices, not mesh vertex indices.
        public let first: Int
        public let second: Int

        public init(_ first: Int, _ second: Int) {
            self.first = first
            self.second = second
        }
    }

    /// An author-selected particle pair that must retain a minimum
    /// separation. Exclude adjacent or intentionally stitched particles
    /// unless the declared separation is compatible with their edge length.
    public struct Separation: Sendable {
        public let first: Int
        public let second: Int
        public let minimumMetres: Double

        public init(_ first: Int, _ second: Int, minimumMetres: Double) {
            self.first = first
            self.second = second
            self.minimumMetres = minimumMetres
        }
    }

    public struct Sphere: Sendable {
        public let center: SIMD3<Float>
        public let radiusMetres: Float

        public init?(center: SIMD3<Float>, radiusMetres: Float) {
            guard center.x.isFinite, center.y.isFinite, center.z.isFinite,
                  radiusMetres.isFinite, radiusMetres > 0 else { return nil }
            self.center = center
            self.radiusMetres = radiusMetres
        }
    }

    /// A round-ended segment at the accepted and requested poses. Endpoints
    /// are interpolated at substeps, in the affected particles' local frame.
    /// A zero-length segment behaves as a sphere. Sampling defaults to substeps.
    public struct Capsule: Sendable {
        public typealias Point = SIMD3<Float>
        public let start, end: Point
        public let previous: (start: Point, end: Point)
        public let radiusMetres: Float
        public let particles: Range<Int>

        public init?(start: Point, end: Point, previous: (start: Point, end: Point)? = nil,
                     radiusMetres: Float, particles: Range<Int>) {
            let prior = previous ?? (start, end)
            guard radiusMetres.isFinite, radiusMetres > 0,
                  particles.lowerBound >= 0, particles.lowerBound < particles.upperBound,
                  particles.upperBound <= 512,
                  [start, end, prior.0, prior.1].allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
            else { return nil }
            self.start = start
            self.end = end
            self.previous = prior
            self.radiusMetres = radiusMetres
            self.particles = particles
        }
    }

    // Compute the segment geometry once per substep. Even exact axial
    // coincidence needs a perpendicular response, never an axial nudge.
    struct Segment {
        typealias V = SIMD3<Double>
        let start, axis, startTravel, endTravel: V
        let inverseLengthSquared: Double
        let radius: Double
        let particles: Range<Int>

        init(_ capsule: Capsule, alpha: Double, substeps: Int) {
            let a = V(capsule.previous.start)*(1-alpha) + V(capsule.start)*alpha
            let b = V(capsule.previous.end)*(1-alpha) + V(capsule.end)*alpha
            start = a
            axis = b-a
            let length = simd_length_squared(axis)
            inverseLengthSquared = length > 1e-24 ? 1 / length : 0
            startTravel = (V(capsule.start) - V(capsule.previous.start)) / Double(substeps)
            endTravel = (V(capsule.end) - V(capsule.previous.end)) / Double(substeps)
            radius = Double(capsule.radiusMetres)
            particles = capsule.particles
        }

        func fraction(_ p: V) -> Double {
            // All fractions coincide on a collapsed segment. Only the
            // midpoint also averages the two incoming endpoint velocities.
            guard inverseLengthSquared != 0 else { return 0.5 }
            return min(1, max(0, simd_dot(p-start,axis)*inverseLengthSquared))
        }

        func nearest(_ p: V) -> V { start + axis * fraction(p) }

        func sweep(from p: V, to q: V) -> V? {
            let a = p - start + startTravel, b = p - (start + axis) + endTravel
            let c = q - start, d = q - (start + axis)
            if simd_reduce_max(simd_max(simd_min(simd_min(a,b),simd_min(c,d)),
                                        -simd_max(simd_max(a,b),simd_max(c,d)))) >= radius { return .zero }
            if startTravel == endTravel {
                // For a translating axis the unclamped closest fraction is
                // affine in time. Within one region (shaft or either cap),
                // the relative radial path is therefore an exact straight
                // line. This also avoids roundoff from a distant endpoint
                // during tangential sliding on a long stationary band.
                let u = simd_dot(a,axis)*inverseLengthSquared
                let v = simd_dot(c,axis)*inverseLengthSquared
                if max(u,v) <= 0 { return SecondarySurface.pointSweep(a,c,radius) }
                if min(u,v) >= 1 { return SecondarySurface.pointSweep(b,d,radius) }
                if min(u,v) >= 0 && max(u,v) <= 1 {
                    return SecondarySurface.pointSweep(a-u*axis, c-v*axis, radius)
                }
            }
            return SecondarySurface.sweep(a,b,c,d,radius)
        }

        func axialNormal(at center: V, previous: V) -> V {
            // Keep the particle on its incoming side relative to this part
            // of the limb. A stationary tie must also ignore endpoint order.
            let t = fraction(center)
            let incoming = previous - center + startTravel*(1-t) + endTravel*t
            func perpendicular(_ v: V) -> V { v - axis * (simd_dot(v,axis)*inverseLengthSquared) }
            let radial = perpendicular(incoming)
            if simd_length_squared(radial) > 1e-24 { return simd_normalize(radial) }
            let other: V = abs(axis.x) <= abs(axis.y) ? [1,0,0] : [0,1,0]
            return simd_normalize(perpendicular(other))
        }
    }

    public struct Configuration: Sendable {
        public let substeps: Int
        public let fullIterations: Int
        public let reducedIterations: Int
        public let damping: Double
        public let maximumSpeed: Double
        public let maximumLocalMetres: Double
        public let stretchToleranceMetres: Double
        public let penetrationToleranceMetres: Double

        public init?(substeps: Int, fullIterations: Int, reducedIterations: Int,
                     damping: Double, maximumSpeed: Double, maximumLocalMetres: Double,
                     stretchToleranceMetres: Double, penetrationToleranceMetres: Double) {
            guard (1...4).contains(substeps), (1...8).contains(fullIterations),
                  (1...fullIterations).contains(reducedIterations), (0...1).contains(damping),
                  (0.01...100).contains(maximumSpeed), (0.01...10_000).contains(maximumLocalMetres),
                  stretchToleranceMetres.isFinite, stretchToleranceMetres >= 0,
                  penetrationToleranceMetres.isFinite, penetrationToleranceMetres >= 0 else { return nil }
            self.substeps = substeps
            self.fullIterations = fullIterations
            self.reducedIterations = reducedIterations
            self.damping = damping
            self.maximumSpeed = maximumSpeed
            self.maximumLocalMetres = maximumLocalMetres
            self.stretchToleranceMetres = stretchToleranceMetres
            self.penetrationToleranceMetres = penetrationToleranceMetres
        }
    }

    public enum Detail: Sendable { case full, reduced }
    public enum ContactSampling: Sendable { case substeps, swept }
    public enum Outcome: Equatable, Sendable { case simulated, skinnedReset, skinnedFallback }
    public enum Failure: Error, Equatable { case invalidTopology, invalidPose, invalidStep, invalidProxy, invalidAcceleration }

    public struct Report: Sendable {
        public let outcome: Outcome
        /// Absolute stretch/compression and penetration on the attempted
        /// solve. Fallback positions are the current authored skin, not a
        /// certificate that those positions pass either limit.
        public let maximumConstraintErrorMetres: Double
        public let maximumPenetrationMetres: Double
        public let constraintVisits: Int
        public let collisionVisits: Int
        /// Largest overlap immediately before an individual projection.
        /// These distinguish active corrections from visits and residuals.
        public let peakPairOverlapMetres: Double
        public let peakProxyOverlapMetres: Double
        /// Capsule-only peaks in input order, included in the overall proxy peak.
        public let peakCapsuleOverlapsMetres: [Double]
        /// Largest swept end correction, separate from sampled penetration.
        public let maximumSweepCorrectionMetres: Double
        /// The final sweep could not prove clearance within its iteration cap.
        public let unresolvedSweep: Bool
    }

    private struct Constraint: Sendable {
        let first: Int
        let second: Int
        let length: Double
        /// Deterministic recovery direction if endpoints coincide.
        let restDirection: SIMD3<Double>
    }

    public let binding: SkinBinding
    public let particles: [Particle]
    public let configuration: Configuration
    private let constraints: [Constraint]
    private let separations: [Constraint]
    private var positions: [SIMD3<Double>]
    private var velocities: [SIMD3<Double>]
    private var priorTargets: [SIMD3<Double>]
    private var lastPose: Skeleton.Pose

    /// Character/skeleton-space positions, ordered by the authored particle
    /// table. Apply to the corresponding posed geometry, not to bind vertices
    /// that will be skinned a second time.
    public var posedPositions: [SIMD3<Float>] { positions.map { SIMD3<Float>($0) } }

    public init(binding: SkinBinding, particles: [Particle], edges: [Edge],
                configuration: Configuration, separations: [Separation] = []) throws {
        guard binding.skeleton.joints.count <= 256,
              (2...512).contains(particles.count), (1...2048).contains(edges.count), separations.count <= 2048,
              particles.contains(where: \.pinned), particles.contains(where: { !$0.pinned }) else {
            throw Failure.invalidTopology
        }
        var vertices = Set<Int>()
        for particle in particles {
            guard binding.mesh.vertices.indices.contains(particle.vertex),
                  vertices.insert(particle.vertex).inserted else { throw Failure.invalidTopology }
        }

        let rest = particles.map { SIMD3<Double>(binding.mesh.vertices[$0.vertex].position) }
        var keys = Set<Int>()
        var built: [Constraint] = []
        var adjacency = [[Int]](repeating: [], count: particles.count)
        // Canonical ordering makes projection order independent of edge authoring order.
        for edge in edges.sorted(by: {
            let la = min($0.first, $0.second), ra = min($1.first, $1.second)
            return la == ra ? max($0.first, $0.second) < max($1.first, $1.second) : la < ra
        }) {
            let a = min(edge.first, edge.second), b = max(edge.first, edge.second)
            guard particles.indices.contains(a), particles.indices.contains(b), a != b,
                  keys.insert(a * particles.count + b).inserted else { throw Failure.invalidTopology }
            let offset = rest[b] - rest[a]
            let length = simd_length(offset)
            guard length.isFinite, length > 1e-6 else { throw Failure.invalidTopology }
            built.append(.init(first: a, second: b, length: length, restDirection: offset / length))
            adjacency[a].append(b); adjacency[b].append(a)
        }
        var separationKeys = Set<Int>()
        var minimumDistances: [Constraint] = []
        for pair in separations.sorted(by: {
            let a = min($0.first, $0.second), b = min($1.first, $1.second)
            return a == b ? max($0.first, $0.second) < max($1.first, $1.second) : a < b
        }) {
            let a = min(pair.first, pair.second), b = max(pair.first, pair.second)
            guard particles.indices.contains(a), particles.indices.contains(b), a != b,
                  !particles[a].pinned || !particles[b].pinned,
                  separationKeys.insert(a * particles.count + b).inserted,
                  pair.minimumMetres.isFinite, pair.minimumMetres > 0,
                  pair.minimumMetres <= configuration.maximumLocalMetres else {
                throw Failure.invalidTopology
            }
            let offset = rest[b] - rest[a]
            let length = simd_length(offset)
            guard length.isFinite else { throw Failure.invalidTopology }
            minimumDistances.append(.init(first: a, second: b, length: pair.minimumMetres,
                restDirection: length > 1e-12 ? offset / length : [1, 0, 0]))
        }
        // Every free vertex needs a constraint path to a pin. Detached
        // islands are not valid guide/garment attachments.
        var connected = Set(particles.indices.filter { particles[$0].pinned })
        var queue = connected.sorted()
        var cursor = 0
        while cursor < queue.count {
            let item = queue[cursor]; cursor += 1
            for neighbor in adjacency[item] where connected.insert(neighbor).inserted {
                queue.append(neighbor)
            }
        }
        guard connected.count == particles.count else { throw Failure.invalidTopology }
        guard let targets = Self.skin(binding, particles: particles, pose: binding.skeleton.restPose,
                                      limit: configuration.maximumLocalMetres) else { throw Failure.invalidPose }
        self.binding = binding
        self.particles = particles
        self.configuration = configuration
        lastPose = binding.skeleton.restPose
        constraints = built
        self.separations = minimumDistances
        positions = targets
        priorTargets = targets
        velocities = Array(repeating: .zero, count: particles.count)
    }

    /// Advance every fixed tick. Reduced detail lowers projection iterations,
    /// never pin refresh or collision cadence. Invalid input leaves all state
    /// unchanged; an exhausting solve returns an explicit skinned fallback.
    @discardableResult
    public mutating func advance(pose: Skeleton.Pose, seconds: Double, acceleration: SIMD3<Float>,
                                 proxies: [Sphere], detail: Detail, reset: Bool = false) throws -> Report {
        try integrate(pose: pose, seconds: seconds, uniform: acceleration, loads: nil,
                      proxies: proxies, detail: detail, reset: reset)
    }

    /// One total character-local acceleration per particle, in authored order.
    /// Pins ignore their loads but all entries must satisfy the uniform limit.
    @discardableResult
    public mutating func advance(pose: Skeleton.Pose, seconds: Double, accelerations: [SIMD3<Float>],
                                 proxies: [Sphere], detail: Detail, reset: Bool = false) throws -> Report {
        try advance(pose: pose, seconds: seconds, accelerations: accelerations,
                    proxies: proxies, capsules: [], detail: detail, reset: reset)
    }

    /// Spheres and capsules share the same 16-proxy work limit.
    @discardableResult
    public mutating func advance(pose: Skeleton.Pose, seconds: Double, accelerations: [SIMD3<Float>],
                                 proxies: [Sphere], capsules: [Capsule],
                                 detail: Detail, reset: Bool = false) throws -> Report {
        try advance(pose: pose, seconds: seconds, accelerations: accelerations, proxies: proxies,
                    capsules: capsules, sampling: .substeps, detail: detail, reset: reset)
    }

    /// Swept mode protects authored separation pairs and moving capsules along
    /// linear substep paths. Legacy sphere proxies remain sampled at endpoints.
    @discardableResult
    public mutating func advance(pose: Skeleton.Pose, seconds: Double, accelerations: [SIMD3<Float>],
                                 proxies: [Sphere], capsules: [Capsule], sampling: ContactSampling,
                                 detail: Detail, reset: Bool = false) throws -> Report {
        guard accelerations.count == particles.count,
              accelerations.allSatisfy({ simd_length(SIMD3<Double>($0)) <= 1_000 })
        else { throw Failure.invalidAcceleration }
        return try integrate(pose: pose, seconds: seconds, uniform: .zero, loads: accelerations,
                             proxies: proxies, capsules: capsules, sampling: sampling, detail: detail, reset: reset)
    }

    private typealias Vector = SIMD3<Double>

    // Exact relative line versus sphere. Use the first intersection normal
    // so a point can slide tangentially but cannot emerge on the far side.
    private static func pointSweep(_ from: Vector, _ to: Vector, _ radius: Double) -> Vector {
        let step = to-from, speed2 = simd_length_squared(step)
        // Match axialNormal's coincidence threshold. Subtracting the
        // projected axis can leave a few ulps along the shaft. They must
        // not turn into a full-radius push when endpoints are reversed.
        guard speed2 > 0, simd_length_squared(from) > 1e-24 else { return .zero }
        let t = max(0, min(1, -simd_dot(from,step)/speed2))
        guard simd_length_squared(from+t*step) < radius*radius else { return .zero }
        let middle = -simd_dot(from,step)/speed2
        let chord2 = max(0, radius*radius - simd_length_squared(from+middle*step))
        let hit = max(0, middle - sqrt(chord2/speed2))
        let normal = simd_normalize(from + hit*step)
        return normal * max(0, radius - simd_dot(to,normal))
    }

    // Relative vectors from both ends of a moving segment. The whole axis
    // stays outside a separating plane until one endpoint reaches it.
    private static func sweep(_ a: Vector, _ b: Vector, _ c: Vector, _ d: Vector, _ radius: Double) -> Vector? {
        // A rotating line can clear the point even when its endpoints
        // cross the initial plane. Its unnormalized moment is quadratic in
        // time. Bound all three Bézier controls along the same direction.
        if b-a != d-c {
            let moment = simd_cross(a,b)
            let limit = radius * max(simd_length(b-a),simd_length(d-c))
            if simd_length(moment) > limit {
                let n = simd_normalize(moment)
                let middle = 0.5*(simd_cross(a,d) + simd_cross(c,b))
                if min(simd_dot(n,middle),simd_dot(n,simd_cross(c,d))) > limit { return .zero }
            }
        }
        var t = 0.0
        for _ in 0..<12 {
            let x = a + (c-a)*t, y = b + (d-b)*t
            let axis = y-x
            let squared = simd_length_squared(axis)
            let fraction = squared > 1e-24 ? min(1, max(0, -simd_dot(x,axis)/squared)) : 0.5
            let radial = x + fraction*axis
            let distance = simd_length(radial)
            // A coincident start has no incoming side. The existing endpoint
            // projection still resolves any overlap there.
            guard distance > 1e-12 else { return t == 0 ? .zero : nil }
            let normal = radial / distance
            let gap = distance - radius
            let depth = radius - min(simd_dot(c,normal), simd_dot(d,normal))
            guard depth > 0 else { return .zero }
            if gap <= radius * 1e-8 {
                // Carry the material point at contact, not the fastest
                // endpoint of the entire rotating limb.
                let push = radius - simd_dot(c + fraction*(d-c),normal)
                if push > 0 { return normal * push }
                return nil
            }
            t += (1-t) * (gap / (gap+depth))
        }
        // Never turn an exhausted search into an invented impulse.
        return nil
    }

    private mutating func integrate(pose: Skeleton.Pose, seconds: Double, uniform: SIMD3<Float>,
                                    loads: [SIMD3<Float>]?, proxies: [Sphere], capsules: [Capsule] = [],
                                    sampling: ContactSampling = .substeps, detail: Detail,
                                    reset: Bool) throws -> Report {
        guard (0.000_001...(1.0 / 15)).contains(seconds) else { throw Failure.invalidStep }
        let force = SIMD3<Double>(uniform)
        guard simd_length(force) <= 1_000 else { throw Failure.invalidAcceleration }
        let limit = configuration.maximumLocalMetres
        guard proxies.count <= 16, capsules.count <= 16 - proxies.count,
              capsules.allSatisfy({ c in
                  c.particles.upperBound <= particles.count && Double(c.radiusMetres) <= limit &&
                  [c.start, c.end, c.previous.start, c.previous.end].allSatisfy {
                      Self.inside(SIMD3<Double>($0), limit)
                  }
              }), proxies.allSatisfy({
            Self.inside(SIMD3<Double>($0.center), configuration.maximumLocalMetres)
                && Double($0.radiusMetres) <= configuration.maximumLocalMetres
        }) else { throw Failure.invalidProxy }
        guard let targets = Self.skin(binding, particles: particles, pose: pose,
                                      limit: configuration.maximumLocalMetres) else { throw Failure.invalidPose }
        var capsulePeaks = [Double](repeating: 0, count: capsules.count)
        if reset {
            lastPose = pose
            resetToSkin(targets)
            return .init(outcome: .skinnedReset, maximumConstraintErrorMetres: 0,
                         maximumPenetrationMetres: 0, constraintVisits: 0, collisionVisits: 0,
                         peakPairOverlapMetres: 0, peakProxyOverlapMetres: 0, peakCapsuleOverlapsMetres: capsulePeaks,
                         maximumSweepCorrectionMetres: 0, unresolvedSweep: false)
        }

        let iterations = detail == .full ? configuration.fullIterations : configuration.reducedIterations
        let step = seconds / Double(configuration.substeps)
        var next = positions, speed = velocities
        var visits = 0, collisions = 0
        var maxError = 0.0, maxPenetration = 0.0
        var pairOverlap = 0.0, proxyOverlap = 0.0
        var sweepCorrection = 0.0
        var unresolvedSweep = false
        for substep in 1...configuration.substeps {
            let alpha = Double(substep) / Double(configuration.substeps)
            let segments = capsules.map { Segment($0, alpha: alpha, substeps: configuration.substeps) }
            let before = next
            for index in next.indices {
                if particles[index].pinned {
                    next[index] = priorTargets[index] * (1 - alpha) + targets[index] * alpha
                } else {
                    let applied = loads.map { SIMD3<Double>($0[index]) } ?? force
                    speed[index] = Self.capped((speed[index] + applied * step) * configuration.damping,
                                               configuration.maximumSpeed)
                    next[index] += speed[index] * step
                }
            }

            for _ in 0..<iterations {
                for c in constraints {
                    visits += 1
                    let a = particles[c.first].pinned ? 0.0 : 1.0
                    let b = particles[c.second].pinned ? 0.0 : 1.0
                    guard a + b > 0 else { continue }
                    let offset = next[c.second] - next[c.first]
                    let length = simd_length(offset)
                    let direction = length > 1e-12 ? offset / length : c.restDirection
                    let correction = direction * ((length - c.length) / (a + b))
                    next[c.first] += correction * a
                    next[c.second] -= correction * b
                }
                // Optional authored self/layer separation. Use the same
                // fixed pin ownership and canonical ordering as distance constraints.
                for c in separations {
                    collisions += 1
                    let a = particles[c.first].pinned ? 0.0 : 1.0
                    let b = particles[c.second].pinned ? 0.0 : 1.0
                    let offset = next[c.second] - next[c.first]
                    let length = simd_length(offset)
                    if length < c.length {
                        pairOverlap = max(pairOverlap, c.length-length)
                    }
                    if sampling == .swept {
                        let old = before[c.second] - before[c.first]
                        let push = Self.pointSweep(old, offset, c.length)
                        if push != .zero {
                            sweepCorrection = max(sweepCorrection, simd_length(push))
                            next[c.first] -= push * (a / (a+b))
                            next[c.second] += push * (b / (a+b))
                            continue
                        }
                    }
                    if length < c.length {
                        let direction = length > 1e-12 ? offset / length : c.restDirection
                        let correction = direction * ((c.length - length) / (a + b))
                        next[c.first] -= correction * a
                        next[c.second] += correction * b
                    }
                }
                for index in next.indices where !particles[index].pinned {
                    for proxy in proxies {
                        collisions += 1
                        let center = SIMD3<Double>(proxy.center)
                        let offset = next[index] - center
                        let length = simd_length(offset)
                        let radius = Double(proxy.radiusMetres)
                        if length < radius {
                            proxyOverlap = max(proxyOverlap, radius-length)
                            let direction: SIMD3<Double> = length > 1e-12 ? offset / length : [1,0,0]
                            next[index] = center + direction * radius
                        }
                    }
                }
                for (slot, segment) in segments.enumerated() {
                    for index in segment.particles where !particles[index].pinned {
                        collisions += 1
                        let center = segment.nearest(next[index])
                        let offset = next[index] - center
                        let length = simd_length(offset)
                        if length < segment.radius {
                            let overlap = segment.radius - length
                            capsulePeaks[slot] = max(capsulePeaks[slot], overlap)
                            proxyOverlap = max(proxyOverlap, overlap)
                        }
                        if sampling == .swept, let push = segment.sweep(from: before[index], to: next[index]),
                           push != .zero {
                            sweepCorrection = max(sweepCorrection, simd_length(push))
                            next[index] += push
                            continue
                        }
                        if length < segment.radius {
                            let normal = length > 1e-12 ? offset / length
                                : segment.axialNormal(at: center, previous: before[index])
                            next[index] = center + normal * segment.radius
                        }
                    }
                }
            }
            guard next.allSatisfy({ Self.inside($0, configuration.maximumLocalMetres) }) else {
                // Unrepresentable intermediate state is never committed.
                throw Failure.invalidPose
            }
            for index in next.indices {
                speed[index] = particles[index].pinned ? .zero
                    : Self.capped((next[index] - before[index]) / step, configuration.maximumSpeed)
            }

            // Each substep must meet the frozen limits; final convergence
            // cannot conceal prolonged penetration during earlier substeps.
            for c in constraints {
                maxError = max(maxError, abs(simd_distance(next[c.first], next[c.second]) - c.length))
            }
            for c in separations {
                maxPenetration = max(maxPenetration, c.length - simd_distance(next[c.first], next[c.second]))
                if sampling == .swept {
                    let old = before[c.second] - before[c.first], offset = next[c.second] - next[c.first]
                    maxPenetration = max(maxPenetration, simd_length(Self.pointSweep(old, offset, c.length)))
                }
            }
            for segment in segments {
                for index in segment.particles where !particles[index].pinned {
                    let point = next[index]
                    maxPenetration = max(maxPenetration, segment.radius - simd_distance(point, segment.nearest(point)))
                    if sampling == .swept {
                        if let push = segment.sweep(from: before[index], to: point) {
                            maxPenetration = max(maxPenetration, simd_length(push))
                        } else { unresolvedSweep = true }
                    }
                }
            }
            for index in next.indices where !particles[index].pinned {
                for proxy in proxies {
                    maxPenetration = max(maxPenetration, Double(proxy.radiusMetres)
                        - simd_distance(next[index], SIMD3<Double>(proxy.center)))
                }
            }
        }

        let outcome: Outcome
        if unresolvedSweep || maxError > configuration.stretchToleranceMetres ||
            maxPenetration > configuration.penetrationToleranceMetres {
            resetToSkin(targets)
            outcome = .skinnedFallback
        } else {
            positions = next
            velocities = speed
            priorTargets = targets
            outcome = .simulated
        }
        lastPose = pose
        return .init(outcome: outcome, maximumConstraintErrorMetres: maxError,
                     maximumPenetrationMetres: maxPenetration, constraintVisits: visits, collisionVisits: collisions,
                     peakPairOverlapMetres: pairOverlap, peakProxyOverlapMetres: proxyOverlap,
                     peakCapsuleOverlapsMetres: capsulePeaks, maximumSweepCorrectionMetres: sweepCorrection,
                     unresolvedSweep: unresolvedSweep)
    }

    private mutating func resetToSkin(_ targets: [SIMD3<Double>]) {
        positions = targets
        priorTargets = targets
        velocities = Array(repeating: .zero, count: particles.count)
    }

    private static func skin(_ binding: SkinBinding, particles: [Particle], pose: Skeleton.Pose,
                             limit: Double) -> [SIMD3<Double>]? {
        guard let palette = binding.palette(for: pose) else { return nil }
        var result: [SIMD3<Double>] = []
        result.reserveCapacity(particles.count)
        for particle in particles {
            guard let position = binding.linearPosition(at: particle.vertex, palette: palette),
                  inside(position, limit) else { return nil }
            result.append(position)
        }
        return result
    }

    private static func capped(_ value: SIMD3<Double>, _ maximum: Double) -> SIMD3<Double> {
        let length = simd_length(value)
        return length > maximum ? value * (maximum / length) : value
    }

    private static func inside(_ point: SIMD3<Double>, _ limit: Double) -> Bool {
        abs(point.x) <= limit && abs(point.y) <= limit && abs(point.z) <= limit
    }
}

extension SecondarySurface {
    /// Drive a compact patch of the same linearly skinned mesh from one free
    /// guide point. Invert its blended linear transform so the simulated
    /// displacement is applied once. Refuse stale poses, singular blends,
    /// oversized displacements or a falloff that would move a pin.
    ///
    /// Use non-overlapping controls if the centres must follow their guides
    /// exactly. This checks the guide, not collisions of interpolated fabric.
    public func linearControl(at particle: Int, for pose: Skeleton.Pose,
                              radii: SIMD3<Float>) -> SkinContour.Control? {
        guard particles.indices.contains(particle), !particles[particle].pinned,
              pose.skeletonID == lastPose.skeletonID, pose.locals == lastPose.locals,
              radii.indices.allSatisfy({ (0.001...2).contains(radii[$0]) }),
              let palette = binding.palette(for: pose) else { return nil }
        let vertex = particles[particle].vertex
        let center = binding.mesh.vertices[vertex].position
        for pin in particles where pin.pinned {
            let delta = (binding.mesh.vertices[pin.vertex].position - center) / radii
            guard simd_length_squared(delta) >= 1 else { return nil }
        }
        let row = binding.influences[vertex]
        var blend = simd_double3x3(diagonal: .zero)
        for lane in 0..<4 where row.weights[lane] > 0 {
            let matrix = palette[Int(row.jointIndices[lane])]
            for col in 0..<3 {
                let v = matrix[col]
                blend[col] += SIMD3<Double>(Double(v.x),Double(v.y),Double(v.z)) * Double(row.weights[lane])
            }
        }
        guard abs(simd_determinant(blend)) > 1e-6 else { return nil }
        // An extreme scale on one axis can hide a collapsed axis in
        // the determinant. Bound error amplification before returning
        // to single-precision skinning (matrix 1-norm condition number).
        let inverse = blend.inverse
        func norm(_ matrix: simd_double3x3) -> Double {
            max(simd_reduce_add(simd_abs(matrix[0])),
                simd_reduce_add(simd_abs(matrix[1])),
                simd_reduce_add(simd_abs(matrix[2])))
        }
        guard norm(blend) * norm(inverse) <= 10_000 else { return nil }
        let offset = inverse * (positions[particle] - priorTargets[particle])
        return .init(center: center, radii: radii, offset: SIMD3<Float>(offset))
    }
}
