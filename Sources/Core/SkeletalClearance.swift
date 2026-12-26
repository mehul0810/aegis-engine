import simd

/// Fit one rigid subtree to a posed set of joint-local spheres. The caller
/// measures the proxy sets, chooses a positive swing axis and owns contact
/// priorities. Use a zero rotation budget when a hand must stay locked.
public struct SkeletalClearance: Sendable {
    public struct Sphere: Sendable {
        fileprivate let jointID: UInt32
        fileprivate let center: SIMD3<Float>
        fileprivate let radiusMetres: Float

        public init?(jointID: UInt32, localCenter: SIMD3<Float>, radiusMetres: Float) {
            guard (0.0001...2).contains(radiusMetres),
                  localCenter.indices.allSatisfy({ (-10...10).contains(localCenter[$0]) }) else { return nil }
            self.jointID = jointID
            center = localCenter
            self.radiusMetres = radiusMetres
        }
    }

    public struct Fit: Sendable {
        public let pose: Skeleton.Pose
        public let radians: Float
        public let minimumGapMetres: Double
    }

    private typealias V = SIMD3<Double>
    private typealias Bound = (joint: Int, sphere: Sphere)
    private let body: SkeletalBody
    private let pivot, parent: Int
    private let moving: [Bound]
    private let fixed: [Bound]

    /// All moving spheres must belong to the pivot or its descendants.
    /// Obstacles must be outside that subtree, under the same skeleton root.
    /// The pivot itself must have a parent.
    public init?(body: SkeletalBody, pivotJointID: UInt32, moving: [Sphere], obstacles: [Sphere]) {
        guard (1...16).contains(moving.count), (1...16).contains(obstacles.count) else { return nil }
        let joints = body.skeleton.joints
        let index = Dictionary(uniqueKeysWithValues: joints.enumerated().map { ($1.id, $0) })
        guard let pivot = index[pivotJointID], let parent = joints[pivot].parentIndex else { return nil }
        var follows = [Bool](repeating: false, count: joints.count)
        var roots = Array(joints.indices)
        for i in joints.indices {
            if let p = joints[i].parentIndex {
                roots[i] = roots[p]
                follows[i] = i == pivot || follows[p]
            }
        }
        func bind(_ spheres: [Sphere], _ movable: Bool) -> [Bound]? {
            var result = [Bound]()
            for sphere in spheres {
                guard let i = index[sphere.jointID], roots[i] == roots[pivot],
                      follows[i] == movable else { return nil }
                result.append((i, sphere))
            }
            return result
        }
        guard let arm = bind(moving, true), let fixed = bind(obstacles, false) else { return nil }
        self.body = body
        self.pivot = pivot
        self.parent = parent
        self.moving = arm
        self.fixed = fixed
    }

    /// Axis is a unit vector in skeleton space. The result changes only the
    /// pivot's local rotation. This is a single-pose proxy test. A caller
    /// interpolating the output must check the resulting pose separately.
    public func fit(_ pose: Skeleton.Pose, axis: SIMD3<Float>, maximumRadians: Float,
                    clearanceMetres: Float) -> Fit? {
        guard (0...Float.pi / 2).contains(maximumRadians), (0...1).contains(clearanceMetres),
              abs(simd_length_squared(axis) - 1) <= 0.00001, let start = frames(pose) else { return nil }
        let direction = simd_normalize(V(axis))
        let required = Double(clearanceMetres)
        let points = positions(moving, start), obstacles = positions(fixed, start)
        let initial = gap(points, obstacles)
        if initial >= required { return Fit(pose: pose, radians: 0, minimumGapMetres: initial) }
        guard maximumRadians > 0 else { return nil }
        guard let angle = correction(points, obstacles, origin: start[pivot].position, axis: direction,
                                     clearance: required, limit: Double(maximumRadians)) else { return nil }
        let radians = Float(angle)
        let localAxis = start[parent].rotation.inverse.act(direction)
        var locals = pose.locals
        let joint = locals[pivot]
        let previous = simd_quatd(vector: SIMD4<Double>(joint.rotationXYZW))
        let rotation = simd_quatd(angle: Double(radians), axis: localAxis) * previous
        guard let new = Skeleton.Transform(translation: joint.translation,
                                           rotationXYZW: SIMD4<Float>(rotation.vector)) else { return nil }
        locals[pivot] = new
        guard let output = body.skeleton.pose(localTransforms: locals), let checked = frames(output) else { return nil }
        // The normalized Float quaternion can encode more than the requested
        // turn. Check and report the actual angular change in the stored pose.
        let delta = simd_quatd(vector: SIMD4<Double>(new.rotationXYZW)) * previous.conjugate
        let applied = 2 * atan2(simd_length(delta.imag), abs(delta.real))
        let final = gap(positions(moving, checked), obstacles)
        guard applied <= Double(maximumRadians), final >= required else { return nil }
        return Fit(pose: output, radians: Float(applied), minimumGapMetres: final)
    }

    private typealias Frame = (position: V, rotation: simd_quatd)

    /// A submillimetre offset can disappear when added to a large Float
    /// root translation. Drop that common translation *before* composition,
    /// keeping the root rotation and validating the original pose and limits.
    private func frames(_ pose: Skeleton.Pose) -> [Frame]? {
        guard body.sample(pose) != nil else { return nil }
        var result = [Frame]()
        result.reserveCapacity(pose.locals.count)
        for (i, local) in pose.locals.enumerated() {
            let rotation = simd_normalize(simd_quatd(vector: SIMD4<Double>(local.rotationXYZW)))
            if let p = body.skeleton.joints[i].parentIndex {
                // Bound bone offsets for the local metric solver only.
                guard local.translation.indices.allSatisfy({ (-10...10).contains(local.translation[$0]) }) else { return nil }
                let previous = result[p]
                let position = previous.position + previous.rotation.act(V(local.translation))
                result.append((position, simd_normalize(previous.rotation * rotation)))
            } else {
                result.append((.zero, rotation))
            }
        }
        return result
    }

    private func positions(_ bindings: [Bound], _ frames: [Frame]) -> [V] {
        bindings.map { i, sphere in
            frames[i].position + frames[i].rotation.act(V(sphere.center))
        }
    }

    private func radii(_ i: Int, _ j: Int) -> Double {
        Double(moving[i].sphere.radiusMetres) + Double(fixed[j].sphere.radiusMetres)
    }

    private func gap(_ points: [V], _ obstacles: [V]) -> Double {
        var distance = Double.infinity
        for i in points.indices {
            for j in obstacles.indices {
                distance = min(distance, simd_distance(points[i], obstacles[j]) - radii(i, j))
            }
        }
        return distance
    }

    /// Each moving centre traces a circle. A sphere cuts at most one arc
    /// out of that circle. Merge forbidden intervals to find the first gap.
    private func correction(_ points: [V], _ obstacles: [V], origin: V, axis: V,
                            clearance: Double, limit: Double) -> Double? {
        var blocked = [(start: Double, end: Double)]()
        for i in points.indices {
            let tangent = simd_cross(axis, points[i] - origin)
            let radial = simd_cross(tangent, axis)
            let center = points[i] - radial
            for j in obstacles.indices {
                let q = obstacles[j] - center
                // Overlap when dot(q, radial*cos(t) + tangent*sin(t)) exceeds threshold.
                let a = simd_dot(q, radial), b = simd_dot(q, tangent)
                let amplitude = hypot(a, b)
                let d = radii(i, j) + clearance
                if amplitude == 0 {
                    guard simd_distance(points[i], obstacles[j]) >= d else { return nil }
                    continue
                }
                let threshold = (simd_length_squared(radial) + simd_length_squared(q) - d * d) / 2
                if threshold >= amplitude { continue }
                guard threshold > -amplitude else { return nil }
                let phase = atan2(b, a)
                let half = acos(threshold / amplitude)
                let start = phase - half, end = phase + half
                if end > 0 && start < limit { blocked.append((start, end)) }
                // An arc crossing -pi can also reach the upper end of our sweep.
                let wrapped = start + 2 * Double.pi
                if wrapped < limit { blocked.append((wrapped, end + 2 * Double.pi)) }
            }
        }
        blocked.sort { $0.start < $1.start }
        var angle = 0.0, ceiling = limit
        for interval in blocked {
            if interval.start > angle {
                ceiling = interval.start
                break
            }
            angle = max(angle, interval.end)
        }
        guard angle <= ceiling else { return nil }
        // Move at most one microradian into the first free interval. Padding
        // the radii instead could close a narrow but valid gap altogether.
        return min(angle + 0.000001, (angle + ceiling) * 0.5)
    }
}
