import AegisCore

extension SkinnedMeshPack {
    /// The outer pack already bounds bytes, tokens and nesting. Limit each
    /// profile table before materializing its elements.
    private struct Rows<Element: Codable>: Codable {
        let values: [Element]
        init(_ values: [Element]) { self.values = values }

        init(from decoder: Decoder) throws {
            var input = try decoder.unkeyedContainer()
            guard let count = input.count, count <= 256 else { throw Rejection.tooLarge }
            var rows = [Element]()
            rows.reserveCapacity(count)
            for _ in 0..<count { rows.append(try input.decode(Element.self)) }
            values = rows
        }

        func encode(to encoder: Encoder) throws {
            try values.encode(to: encoder)
        }
    }

    struct BodyRecord: Codable {
        private struct Segment: Codable {
            let jointID: UInt32
            let kilograms: Double
            let localCenter: SIMD3<Float>
        }

        private struct Marker: Codable {
            let id, jointID: UInt32
            let localPoint, localAxis: SIMD3<Float>
        }

        private struct Limit: Codable {
            let jointID: UInt32
            let localAxis: SIMD3<Float>
            let twistRadians: SIMD2<Float>
            let maximumSwingRadians: Float
            let coupled: Bool
            let parentRatio, toleranceRadians: Float
        }

        let layoutSHA256: String
        private let version: Int
        private let skeletonID: UInt64
        private let source: String
        private let referenceID: UInt64?
        private let kilograms: Double
        private let segments: Rows<Segment>
        private let landmarks: Rows<Marker>
        private let jointLimits: Rows<Limit>

        init(_ body: SkeletalBody, layoutSHA256: String) {
            self.layoutSHA256 = layoutSHA256
            version = 1
            skeletonID = body.skeleton.id
            switch body.source {
            case .authored:
                source = "authored"
                referenceID = nil
            case .measured(let id):
                source = "measured"
                referenceID = id
            }
            kilograms = body.kilograms
            segments = Rows(body.segments.map {
                Segment(jointID: $0.jointID, kilograms: $0.kilograms, localCenter: $0.localCenter)
            })
            landmarks = Rows(body.landmarks.sorted { $0.id < $1.id }.map {
                Marker(id: $0.id, jointID: $0.jointID, localPoint: $0.localPoint, localAxis: $0.localAxis)
            })
            jointLimits = Rows(body.jointLimits.map {
                Limit(jointID: $0.jointID, localAxis: $0.localAxis, twistRadians: $0.twistRadians,
                      maximumSwingRadians: $0.maximumSwingRadians, coupled: $0.coupling != nil,
                      parentRatio: $0.coupling?.parentRatio ?? 0, toleranceRadians: $0.coupling?.toleranceRadians ?? 0)
            })
        }

        func bind(to rig: Skeleton) throws -> SkeletalBody {
            let origin: SkeletalBody.Source
            switch (source, referenceID) {
            case ("authored", nil): origin = .authored
            case ("measured", let id?): origin = .measured(referenceID: id)
            default: throw Rejection.invalidRig
            }
            let limits = try jointLimits.values.map { row -> SkeletalBody.JointLimit in
                var coupling: SkeletalBody.JointLimit.Coupling?
                if row.coupled {
                    coupling = .init(parentRatio: row.parentRatio, toleranceRadians: row.toleranceRadians)
                    guard coupling != nil else { throw Rejection.invalidRig }
                } else if row.parentRatio != 0 || row.toleranceRadians != 0 {
                    throw Rejection.invalidRig
                }
                guard let limit = SkeletalBody.JointLimit(jointID: row.jointID, localAxis: row.localAxis,
                    twistRadians: row.twistRadians, maximumSwingRadians: row.maximumSwingRadians, coupling: coupling)
                else { throw Rejection.invalidRig }
                return limit
            }
            guard let body = SkeletalBody(version: version, skeletonID: skeletonID, skeleton: rig, source: origin,
                kilograms: kilograms, segments: segments.values.map {
                    .init(jointID: $0.jointID, kilograms: $0.kilograms, localCenter: $0.localCenter)
                }, landmarks: landmarks.values.map {
                    .init(id: $0.id, jointID: $0.jointID, localPoint: $0.localPoint, localAxis: $0.localAxis)
                }, jointLimits: limits) else { throw Rejection.invalidRig }
            return body
        }
    }
}
