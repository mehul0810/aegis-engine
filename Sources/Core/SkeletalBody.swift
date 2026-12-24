import simd

/// Optional rigid segment data for a particular ordered skeleton. Coordinates
/// use its right-handed joint frames in metres. The caller owns the mapping
/// from landmark IDs to anatomical or other application-specific meanings.
public struct SkeletalBody: Sendable {
    public enum Source: Equatable, Sendable {
        case authored
        /// Opaque ID in the caller's reference catalog. This label cannot
        /// establish rights, measurement accuracy or suitability on its own.
        case measured(referenceID: UInt64)
    }

    public struct Segment: Sendable {
        public let jointID: UInt32
        public let kilograms: Double
        public let localCenter: SIMD3<Float>

        public init(jointID: UInt32, kilograms: Double, localCenter: SIMD3<Float>) {
            self.jointID = jointID
            self.kilograms = kilograms
            self.localCenter = localCenter
        }
    }

    public struct Landmark: Equatable, Sendable {
        public let id: UInt32
        public let jointID: UInt32
        public let localPoint: SIMD3<Float>
        public let localAxis: SIMD3<Float>

        public init(id: UInt32, jointID: UInt32, localPoint: SIMD3<Float>, localAxis: SIMD3<Float>) {
            self.id = id
            self.jointID = jointID
            self.localPoint = localPoint
            self.localAxis = localAxis
        }
    }

    public struct Frame: Sendable {
        public let point: SIMD3<Float>
        public let axis: SIMD3<Float>
    }

    public struct Sample: Sendable {
        public let globals: [simd_float4x4]
        public let centerOfMass: SIMD3<Double>
        public let landmarks: [UInt32: Frame]

        public struct LandmarkError: Equatable, Sendable {
            public let id: UInt32
            public let distanceMetres: Double
            public let axisAngleRadians: Double
        }

        /// Compare samples expressed in the same coordinate frame using the caller's
        /// landmark IDs. Returns nil for incomplete correspondence. This measures
        /// direction, not twist about the axis, and does not authorize a replacement.
        public func landmarkErrors(from reference: Sample) -> [LandmarkError]? {
            guard landmarks.count == reference.landmarks.count else { return nil }
            var errors: [LandmarkError] = []
            errors.reserveCapacity(landmarks.count)
            for id in landmarks.keys.sorted() {
                guard let candidate = landmarks[id], let expected = reference.landmarks[id] else { return nil }
                let a = SIMD3<Double>(candidate.axis), b = SIMD3<Double>(expected.axis)
                let angle = atan2(simd_length(simd_cross(a, b)), simd_dot(a, b))
                let distance = simd_distance(SIMD3<Double>(candidate.point), SIMD3<Double>(expected.point))
                errors.append(.init(id: id, distanceMetres: distance, axisAngleRadians: angle))
            }
            return errors
        }
    }

    /// The target is the landmark point, not its owning joint's origin.
    /// Orientation specifies the full owning joint rotation in skeleton space.
    public struct Contact: Sendable {
        public let landmarkID: UInt32
        public let target: SIMD3<Float>
        public let orientationXYZW: SIMD4<Float>
        public let bendDirection: SIMD3<Float>

        public init?(landmarkID: UInt32, target: SIMD3<Float>, orientationXYZW: SIMD4<Float>,
                     bendDirection: SIMD3<Float>) {
            guard let frame = Skeleton.Transform(translation: target, rotationXYZW: orientationXYZW),
                  SkeletalBody.finite(bendDirection) else { return nil }
            self.landmarkID = landmarkID
            self.target = target
            self.orientationXYZW = frame.rotationXYZW
            self.bendDirection = bendDirection
        }
    }

    public let skeleton: Skeleton
    public let source: Source
    public let kilograms: Double
    private let masses: [(index: Int, segment: Segment)]
    private let markers: [(index: Int, marker: Landmark)]
    private let limits: [BoundLimit]

    // The pack writer serializes only the validated, bound definition.
    package var segments: [Segment] { masses.map { $0.segment } }
    package var landmarks: [Landmark] { markers.map { $0.marker } }
    package var jointLimits: [JointLimit] { limits.map { $0.limit } }

    public enum ProfileMismatch: Equatable, Sendable {
        case invalidTolerance, skeleton, source, segmentSet, landmarks, jointLimits
        case mass(jointID: UInt32)
        case center(jointID: UInt32)
    }

    /// Compare a candidate with a caller-approved profile before installation.
    /// Only segment centres may vary, by the given Euclidean distance in metres.
    /// Matching a reference ID does not authenticate the caller's catalog.
    public func mismatch(from reference: SkeletalBody,
                         centerToleranceMetres tolerance: Double = 0) -> ProfileMismatch? {
        guard tolerance.isFinite, tolerance >= 0 else { return .invalidTolerance }
        guard skeleton.id == reference.skeleton.id,
              skeleton.joints == reference.skeleton.joints else { return .skeleton }
        guard source == reference.source else { return .source }
        // Both bindings already order masses by joint ID and limits by joint index.
        guard masses.elementsEqual(reference.masses, by: { $0.index == $1.index })
        else { return .segmentSet }
        for (candidate, expected) in zip(masses, reference.masses) {
            let a = candidate.segment, b = expected.segment
            guard a.kilograms == b.kilograms else { return .mass(jointID: a.jointID) }
            guard simd_distance(SIMD3<Double>(a.localCenter), SIMD3<Double>(b.localCenter)) <= tolerance
            else { return .center(jointID: a.jointID) }
        }
        guard limits.elementsEqual(reference.limits, by: { $0.limit == $1.limit })
        else { return .jointLimits }
        guard markers.count == reference.markers.count else { return .landmarks }
        let expected = Dictionary(uniqueKeysWithValues: reference.markers.map { ($0.marker.id, $0.marker) })
        guard markers.allSatisfy({ expected[$0.marker.id] == $0.marker }) else { return .landmarks }
        return nil
    }

    /// Version 1 accepts up to 256 rigid joints, one mass per contributing
    /// joint and up to 256 unique markers. Helper joints may be massless.
    public init?(version: Int, skeletonID: UInt64, skeleton: Skeleton, source: Source,
                 kilograms: Double, segments: [Segment], landmarks: [Landmark]) {
        self.init(version: version, skeletonID: skeletonID, skeleton: skeleton, source: source,
                  kilograms: kilograms, segments: segments, landmarks: landmarks, jointLimits: [])
    }

    /// Bind optional rest-frame rotation limits using stable joint IDs.
    /// A coupled joint requires its immediate parent to have a limit too.
    public init?(version: Int, skeletonID: UInt64, skeleton: Skeleton, source: Source,
                 kilograms: Double, segments: [Segment], landmarks: [Landmark], jointLimits: [JointLimit]) {
        guard version == 1, skeletonID == skeleton.id, skeleton.joints.count <= 256,
              jointLimits.count <= skeleton.joints.count,
              (1...skeleton.joints.count).contains(segments.count), (1...256).contains(landmarks.count),
              kilograms.isNormal, kilograms > 0,
              skeleton.joints.allSatisfy({ $0.restLocal.scale == SIMD3(repeating: 1) }) else { return nil }
        let indices = Dictionary(uniqueKeysWithValues: skeleton.joints.enumerated().map { ($1.id, $0) })
        guard let limits = Self.bind(jointLimits, to: skeleton, indices: indices) else { return nil }
        self.limits = limits
        var masses = [(Int, Segment)]()
        var total = 0.0
        // Stable summation order even for input from an unordered authoring map.
        for segment in segments.sorted(by: { $0.jointID < $1.jointID }) {
            guard let index = indices[segment.jointID], index != masses.last?.0,
                  segment.kilograms.isNormal, segment.kilograms > 0,
                  Self.finite(segment.localCenter) else { return nil }
            total += segment.kilograms
            masses.append((index, segment))
        }
        guard total.isFinite, abs(total - kilograms) <= kilograms * 1e-6 else { return nil }
        var markers = [(Int, Landmark)]()
        var ids = Set<UInt32>()
        for marker in landmarks {
            guard let index = indices[marker.jointID], ids.insert(marker.id).inserted,
                  Self.finite(marker.localPoint), abs(simd_length_squared(marker.localAxis) - 1) <= 1e-5
            else { return nil }
            markers.append((index, marker))
        }
        self.skeleton = skeleton
        self.source = source
        self.kilograms = total
        self.masses = masses
        self.markers = markers
        guard sample(skeleton.restPose) != nil else { return nil }
    }

    /// Evaluate once and reuse the same globals for motion and contact checks.
    /// Rebind to changed proportions instead of inferring mass from scale.
    public func sample(_ pose: Skeleton.Pose) -> Sample? {
        sample(pose) { _, _ in }
    }

    public struct PosedSegment: Equatable, Sendable {
        public let jointID: UInt32
        public let kilograms: Double
        public let centerMetres: SIMD3<Double>
    }

    /// Opt-in diagnostic for comparing individual segments, even when opposite
    /// errors cancel in the aggregate centre. Ordered by joint ID, in skeleton space.
    public func sampleWithSegments(_ pose: Skeleton.Pose) -> (sample: Sample, segments: [PosedSegment])? {
        var segments: [PosedSegment] = []
        segments.reserveCapacity(masses.count)
        let result = sample(pose) { segment, center in
            segments.append(.init(jointID: segment.jointID, kilograms: segment.kilograms, centerMetres: center))
        }
        guard let result else { return nil }
        return (result, segments)
    }

    private func sample(_ pose: Skeleton.Pose, observe: (Segment, SIMD3<Double>) -> Void) -> Sample? {
        guard pose.skeletonID == skeleton.id, pose.locals.count == skeleton.joints.count,
              pose.locals.allSatisfy({ $0.scale == SIMD3(repeating: 1) }),
              accepts(limits, pose),
              let globals = skeleton.globalMatrices(for: pose) else { return nil }
        var center = SIMD3<Double>.zero
        for (index, segment) in masses {
            let p = Self.transform(globals[index], segment.localCenter, 1)
            guard Self.finite(p) else { return nil }
            let position = SIMD3<Double>(p)
            observe(segment, position)
            center += position * (segment.kilograms / kilograms)
        }
        var frames = [UInt32: Frame](minimumCapacity: markers.count)
        for (index, marker) in markers {
            let point = Self.transform(globals[index], marker.localPoint, 1)
            let axis = Self.transform(globals[index], marker.localAxis, 0)
            guard Self.finite(point), abs(simd_length_squared(axis) - 1) <= 0.001 else { return nil }
            frames[marker.id] = Frame(point: point, axis: simd_normalize(axis))
        }
        return Sample(globals: globals, centerOfMass: center, landmarks: frames)
    }

    /// Fit one or two independent rigid chains atomically. A clamped reach
    /// succeeds only if every final landmark meets both caller tolerances.
    /// Blend toward the returned pose separately for acquisition and release.
    public func fitting(_ pose: Skeleton.Pose, contacts: [Contact],
                        positionToleranceMetres: Float, angleToleranceRadians: Float) -> Skeleton.Pose? {
        guard (1...2).contains(contacts.count), positionToleranceMetres.isFinite, positionToleranceMetres >= 0,
              (0...Float.pi).contains(angleToleranceRadians),
              pose.skeletonID == skeleton.id, pose.locals.count == skeleton.joints.count,
              pose.locals.allSatisfy({ $0.scale == SIMD3(repeating: 1) }) else { return nil }
        var candidate = pose
        var chains = [(tip: Int, root: Int)]()
        for contact in contacts {
            guard let (tip, marker) = markers.first(where: { $0.marker.id == contact.landmarkID }),
                  let middle = skeleton.joints[tip].parentIndex,
                  let root = skeleton.joints[middle].parentIndex else { return nil }
            // Neither driven root may affect the other tip, even through a
            // longer descendant chain whose three driven joints are distinct.
            func affects(_ ancestor: Int, _ child: Int) -> Bool {
                var index: Int? = child
                while let current = index {
                    if current == ancestor { return true }
                    index = skeleton.joints[current].parentIndex
                }
                return false
            }
            if let first = chains.first, affects(first.root, tip) || affects(root, first.tip) { return nil }
            let offset = simd_quatf(vector: contact.orientationXYZW).act(marker.localPoint)
            guard let fit = skeleton.fitting(candidate, tip: tip, to: contact.target - offset,
                                            bendDirection: contact.bendDirection,
                                            tipOrientation: contact.orientationXYZW) else { return nil }
            chains.append((tip, root))
            candidate = fit
        }
        guard let result = sample(candidate) else { return nil }
        for (contact, chain) in zip(contacts, chains) {
            // Squaring a small Float residual can underflow to zero and
            // incorrectly admit a near miss at exact contact tolerance.
            guard let point = result.landmarks[contact.landmarkID]?.point,
                  simd_distance(SIMD3<Double>(point), SIMD3<Double>(contact.target)) <= Double(positionToleranceMetres)
            else { return nil }
            let actual = simd_quatf(result.globals[chain.tip])
            let delta = simd_quatd(vector: SIMD4<Double>(actual.vector)).conjugate
                * simd_quatd(vector: SIMD4<Double>(contact.orientationXYZW))
            guard 2 * atan2(simd_length(delta.imag), abs(delta.real)) <= Double(angleToleranceRadians) else { return nil }
        }
        return candidate
    }

    private static func finite(_ v: SIMD3<Float>) -> Bool {
        v.x.isFinite && v.y.isFinite && v.z.isFinite
    }

    private static func transform(_ matrix: simd_float4x4, _ v: SIMD3<Float>, _ w: Float) -> SIMD3<Float> {
        let p = matrix * SIMD4(v, w)
        return [p.x, p.y, p.z]
    }
}
