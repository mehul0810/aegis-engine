import simd

extension SkeletalBody {
    /// Independent reference measurements for one declared pose in the same
    /// right-handed, Y-up skeleton-space metre frame as the candidate. These
    /// rows are supplied by the consumer; an ID is not proof of measurement
    /// accuracy, provenance, rights, or anatomical suitability.
    public struct MeasurementReference: Sendable {
        public struct Segment: Sendable {
            public let jointID: UInt32
            public let jointCenterMetres: SIMD3<Float>
            public let massCenterMetres: SIMD3<Float>
            public let kilograms: Double
            public let jointToleranceMetres: Double
            public let centerToleranceMetres: Double
            public let massToleranceKilograms: Double

            public init(jointID: UInt32, jointCenterMetres: SIMD3<Float>,
                        massCenterMetres: SIMD3<Float>, kilograms: Double,
                        jointToleranceMetres: Double, centerToleranceMetres: Double,
                        massToleranceKilograms: Double) {
                self.jointID = jointID
                self.jointCenterMetres = jointCenterMetres
                self.massCenterMetres = massCenterMetres
                self.kilograms = kilograms
                self.jointToleranceMetres = jointToleranceMetres
                self.centerToleranceMetres = centerToleranceMetres
                self.massToleranceKilograms = massToleranceKilograms
            }
        }

        public struct Landmark: Sendable {
            public let id: UInt32
            public let jointID: UInt32
            public let pointMetres: SIMD3<Float>
            public let axis: SIMD3<Float>
            public let pointToleranceMetres: Double
            public let axisToleranceRadians: Double

            public init(id: UInt32, jointID: UInt32, pointMetres: SIMD3<Float>, axis: SIMD3<Float>,
                        pointToleranceMetres: Double, axisToleranceRadians: Double) {
                self.id = id
                self.jointID = jointID
                self.pointMetres = pointMetres
                self.axis = axis
                self.pointToleranceMetres = pointToleranceMetres
                self.axisToleranceRadians = axisToleranceRadians
            }
        }

        /// Independent whole-body centre in the same declared pose/frame;
        /// distinct from the individual segment rows and their tolerances.
        public struct CenterOfMass: Sendable {
            public let pointMetres: SIMD3<Float>
            public let toleranceMetres: Double

            public init(pointMetres: SIMD3<Float>, toleranceMetres: Double) {
                self.pointMetres = pointMetres
                self.toleranceMetres = toleranceMetres
            }
        }

        public let referenceID: UInt64
        public let kilograms: Double
        public let massToleranceKilograms: Double
        public let segments: [Segment]
        public let landmarks: [Landmark]
        public let centerOfMass: CenterOfMass?

        /// Freeze the reference and limits before evaluating the candidate.
        /// One row per contributing joint and one row per landmark; helper
        /// joints without mass need not contribute segment measurements.
        public init?(version: Int, referenceID: UInt64, kilograms: Double,
                     massToleranceKilograms: Double, segments: [Segment], landmarks: [Landmark],
                     centerOfMass: CenterOfMass? = nil) {
            guard version == 1, (1...256).contains(segments.count), (1...256).contains(landmarks.count),
                  kilograms.isNormal, kilograms > 0, Self.tolerance(massToleranceKilograms) else { return nil }

            if let centerOfMass {
                guard Self.finite(centerOfMass.pointMetres),
                      Self.tolerance(centerOfMass.toleranceMetres) else { return nil }
            }

            // Canonical order ensures identical accumulation and reporting
            // regardless of ordering in the external reference catalog.
            let orderedSegments = segments.sorted { $0.jointID < $1.jointID }
            var sum = 0.0
            var previousJoint: UInt32?
            for row in orderedSegments {
                guard row.jointID != previousJoint, row.kilograms.isNormal, row.kilograms > 0,
                      Self.finite(row.jointCenterMetres), Self.finite(row.massCenterMetres),
                      Self.tolerance(row.jointToleranceMetres), Self.tolerance(row.centerToleranceMetres),
                      Self.tolerance(row.massToleranceKilograms) else { return nil }
                sum += row.kilograms
                previousJoint = row.jointID
            }
            guard sum.isFinite, abs(sum - kilograms) <= kilograms * 1e-6 else { return nil }

            let orderedLandmarks = landmarks.sorted { $0.id < $1.id }
            var previousLandmark: UInt32?
            for row in orderedLandmarks {
                guard row.id != previousLandmark, Self.finite(row.pointMetres),
                      abs(simd_length_squared(row.axis) - 1) <= 1e-5,
                      Self.tolerance(row.pointToleranceMetres),
                      (0...Double.pi).contains(row.axisToleranceRadians) else { return nil }
                previousLandmark = row.id
            }

            self.referenceID = referenceID
            self.kilograms = kilograms
            self.massToleranceKilograms = massToleranceKilograms
            self.segments = orderedSegments
            self.landmarks = orderedLandmarks
            self.centerOfMass = centerOfMass
        }

        private static func tolerance(_ value: Double) -> Bool { value.isFinite && value >= 0 }
        private static func finite(_ value: SIMD3<Float>) -> Bool {
            value.x.isFinite && value.y.isFinite && value.z.isFinite
        }
    }

    public struct MeasurementComparison: Sendable {
        public struct SegmentError: Equatable, Sendable {
            public let jointID: UInt32
            public let jointDistanceMetres: Double
            public let centerDistanceMetres: Double
            public let massDifferenceKilograms: Double
            public let accepted: Bool
        }

        public struct LandmarkError: Equatable, Sendable {
            public let id: UInt32
            public let pointDistanceMetres: Double
            public let axisAngleRadians: Double
            public let accepted: Bool
        }

        public let referenceID: UInt64
        public let skeletonID: UInt64
        public let candidateSource: Source
        public let totalMassDifferenceKilograms: Double
        public let totalMassAccepted: Bool
        public let centerOfMassDistanceMetres: Double?
        public let centerOfMassAccepted: Bool?
        public let segmentErrors: [SegmentError]
        public let landmarkErrors: [LandmarkError]

        public var accepted: Bool {
            totalMassAccepted && centerOfMassAccepted != false && segmentErrors.allSatisfy(\.accepted) && landmarkErrors.allSatisfy(\.accepted)
        }
    }

    /// Compare independent rows with the actual body sampled from its rig.
    /// Default to the rest pose. The caller aligns the pose and reference
    /// coordinate frame before invoking this load/cook-time diagnostic.
    /// Return nil for invalid sampling or incomplete/mismatched identities,
    /// rather than allowing missing rows to pass. A finite residual outside
    /// a supplied limit returns a report with accepted == false.
    public func compareMeasurements(to reference: MeasurementReference,
                                    pose: Skeleton.Pose? = nil) -> MeasurementComparison? {
        guard let actual = sampleWithSegments(pose ?? skeleton.restPose),
              reference.segments.count == actual.segments.count,
              reference.landmarks.count == actual.sample.landmarks.count else { return nil }

        // The body constructor already bounds the ordered joint, mass and
        // marker tables. Resolve each identifier once rather than repeatedly
        // searching the skeleton.
        let indices = Dictionary(uniqueKeysWithValues: skeleton.joints.enumerated().map { ($1.id, $0) })
        let markerJoints = Dictionary(uniqueKeysWithValues: landmarks.map { ($0.id, $0.jointID) })
        var segmentErrors = [MeasurementComparison.SegmentError]()
        segmentErrors.reserveCapacity(reference.segments.count)
        for (expected, posed) in zip(reference.segments, actual.segments) {
            guard expected.jointID == posed.jointID, let index = indices[expected.jointID] else { return nil }
            let column = actual.sample.globals[index].columns.3
            let joint = SIMD3<Double>(Double(column.x), Double(column.y), Double(column.z))
            let jointDistance = simd_distance(joint, SIMD3<Double>(expected.jointCenterMetres))
            let centerDistance = simd_distance(posed.centerMetres, SIMD3<Double>(expected.massCenterMetres))
            let massDifference = abs(posed.kilograms - expected.kilograms)
            segmentErrors.append(.init(jointID: expected.jointID, jointDistanceMetres: jointDistance,
                                       centerDistanceMetres: centerDistance, massDifferenceKilograms: massDifference,
                                       accepted: jointDistance <= expected.jointToleranceMetres
                                           && centerDistance <= expected.centerToleranceMetres
                                           && massDifference <= expected.massToleranceKilograms))
        }

        var landmarkErrors = [MeasurementComparison.LandmarkError]()
        landmarkErrors.reserveCapacity(reference.landmarks.count)
        for expected in reference.landmarks {
            guard markerJoints[expected.id] == expected.jointID,
                  let posed = actual.sample.landmarks[expected.id] else { return nil }
            let pointDistance = simd_distance(SIMD3<Double>(posed.point), SIMD3<Double>(expected.pointMetres))
            let a = SIMD3<Double>(posed.axis), b = SIMD3<Double>(expected.axis)
            // A directed axis is not interchangeable with its negation.
            // atan2 preserves small angle differences near parallel vectors.
            let angle = atan2(simd_length(simd_cross(a, b)), simd_dot(a, b))
            landmarkErrors.append(.init(id: expected.id, pointDistanceMetres: pointDistance,
                                        axisAngleRadians: angle,
                                        accepted: pointDistance <= expected.pointToleranceMetres
                                            && angle <= expected.axisToleranceRadians))
        }

        let centerDistance: Double? = reference.centerOfMass.map {
            simd_distance(actual.sample.centerOfMass, SIMD3<Double>($0.pointMetres))
        }
        let centerAccepted: Bool? = reference.centerOfMass.map {
            guard let centerDistance else { return false }
            return centerDistance.isFinite && centerDistance <= $0.toleranceMetres
        }
        let difference = abs(kilograms - reference.kilograms)
        return .init(referenceID: reference.referenceID, skeletonID: skeleton.id,
                     candidateSource: source, totalMassDifferenceKilograms: difference,
                     totalMassAccepted: difference <= reference.massToleranceKilograms,
                     centerOfMassDistanceMetres: centerDistance, centerOfMassAccepted: centerAccepted,
                     segmentErrors: segmentErrors, landmarkErrors: landmarkErrors)
    }
}
