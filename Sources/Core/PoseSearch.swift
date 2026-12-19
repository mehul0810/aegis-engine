import simd

/// Search authored clip instants against the current blended pose and one
/// desired root displacement. The existing clip player owns all playback.
public struct PoseSearch: Sendable {
    public enum Contact: Equatable, Sendable { case airborne, left, right, both }

    public struct Sample: Equatable, Sendable {
        public let clip: Int
        public let timeSeconds: Double
        public let contact: Contact

        public init(clip: Int, timeSeconds: Double, contact: Contact) {
            self.clip = clip
            self.timeSeconds = timeSeconds
            self.contact = contact
        }
    }

    public enum Failure: Error, Equatable {
        case invalidConfiguration, invalidSample, invalidQuery, noCompatibleContact, invalidPose
    }

    private struct Candidate: Sendable {
        let sample: Sample
        let features: [SIMD3<Double>]
        let displacement: SIMD2<Double>
    }

    public private(set) var player: SkeletalClipPlayer
    private let skeleton: Skeleton
    private let featureJoints: [Int]
    private let candidates: [Candidate]

    /// Build outside the frame loop. Joint zero must be the sole root.
    /// Contact labels are authored at the sample time. No loop is inferred.
    public init(skeleton: Skeleton, clips: [SkeletalClip], samples: [Sample], featureJoints: [Int],
                horizonSeconds: Double, initialIndex: Int = 0) throws {
        guard (2...256).contains(skeleton.joints.count),
              skeleton.joints.dropFirst().allSatisfy({ $0.parentIndex != nil }),
              (1...16).contains(featureJoints.count), Set(featureJoints).count == featureJoints.count,
              featureJoints.allSatisfy({ (1..<skeleton.joints.count).contains($0) }),
              horizonSeconds.isFinite, horizonSeconds > 0, (1...512).contains(samples.count),
              let player = SkeletalClipPlayer(skeleton: skeleton, clips: clips, initialIndex: initialIndex,
                                              wrap: .clamp, maximumClips: 32, maximumKeyframes: 65536)
        else { throw Failure.invalidConfiguration }

        guard Self.relativeMatrices(skeleton, player.pose) != nil else { throw Failure.invalidPose }
        guard samples.allSatisfy({ clips.indices.contains($0.clip) && $0.timeSeconds.isFinite && $0.timeSeconds >= 0 })
        else { throw Failure.invalidSample }
        let ordered = samples.sorted {
            $0.clip == $1.clip ? $0.timeSeconds < $1.timeSeconds : $0.clip < $1.clip
        }
        var candidates: [Candidate] = []
        for sample in ordered {
            if let last = candidates.last?.sample, last.clip == sample.clip,
               last.timeSeconds == sample.timeSeconds { throw Failure.invalidSample }
            let clip = clips[sample.clip]
            let end = sample.timeSeconds + horizonSeconds
            guard end > sample.timeSeconds, end <= clip.durationSeconds,
                  let pose = clip.sample(at: sample.timeSeconds), let future = clip.sample(at: end)
            else { throw Failure.invalidSample }
            guard skeleton.globalMatrices(for: future) != nil else { throw Failure.invalidPose }
            let delta = SIMD3<Double>(future.locals[0].translation) - SIMD3<Double>(pose.locals[0].translation)
            let features = try Self.features(skeleton, pose, featureJoints)
            candidates.append(Candidate(sample: sample, features: features, displacement: [delta.x, delta.z]))
        }
        self.player = player
        self.skeleton = skeleton
        self.featureJoints = featureJoints
        self.candidates = candidates
    }

    /// Displacement is in the same XZ axes and metres as authored root translation.
    /// Weight zero selects by pose alone. One selects by trajectory alone.
    @discardableResult
    public mutating func select(displacementXZ: SIMD2<Float>, contact: Contact,
                                trajectoryWeight: Double, fadeSeconds: Double) throws -> Sample {
        guard displacementXZ.x.isFinite, displacementXZ.y.isFinite, (0...1).contains(trajectoryWeight),
              fadeSeconds.isFinite, fadeSeconds >= 0 else { throw Failure.invalidQuery }
        let current = try Self.features(skeleton, player.pose, featureJoints)
        var lowest = Double.infinity
        var winner: Sample?
        for candidate in candidates where candidate.sample.contact == contact {
            let trajectory = simd_length_squared(candidate.displacement - SIMD2<Double>(displacementXZ))
            var pose = 0.0
            for i in current.indices {
                pose += simd_length_squared(current[i] - candidate.features[i])
            }
            let cost = (1 - trajectoryWeight) * (pose / Double(current.count)) + trajectoryWeight * trajectory
            if cost < lowest {
                lowest = cost
                winner = candidate.sample
            }
        }
        guard let winner else { throw Failure.noCompatibleContact }
        guard player.play(winner.clip, at: winner.timeSeconds, wrap: .clamp, fadeSeconds: fadeSeconds)
        else { throw Failure.invalidPose }
        return winner
    }

    @discardableResult
    public mutating func advance(seconds: Double) -> Bool {
        advancePlayer { $0.advance(seconds: seconds) }
    }

    /// Drive the selected take from accepted travel, including stationary fades.
    /// The cycle distance refers to the full clip, even after a mid-clip selection.
    @discardableResult
    public mutating func advance(seconds: Double, distanceMetres: Double, metresPerCycle: Double) -> Bool {
        advancePlayer {
            $0.advance(seconds: seconds, distanceMetres: distanceMetres, metresPerCycle: metresPerCycle)
        }
    }

    private mutating func advancePlayer(_ step: (inout SkeletalClipPlayer) -> Bool) -> Bool {
        var next = player
        guard step(&next), Self.relativeMatrices(skeleton, next.pose) != nil else { return false }
        player = next
        return true
    }

    private static func relativeMatrices(_ skeleton: Skeleton, _ pose: Skeleton.Pose) -> [simd_float4x4]? {
        // Check the actual published hierarchy as well as the search frame.
        guard let globals = skeleton.globalMatrices(for: pose) else { return nil }
        let root = pose.locals[0]
        if root.translation == .zero { return globals }
        // Subtraction after Float composition can erase sub-metre joint offsets.
        var locals = pose.locals
        guard let centered = Skeleton.Transform(rotationXYZW: root.rotationXYZW, scale: root.scale) else { return nil }
        locals[0] = centered
        guard let relative = skeleton.pose(localTransforms: locals) else { return nil }
        return skeleton.globalMatrices(for: relative)
    }

    private static func features(_ skeleton: Skeleton, _ pose: Skeleton.Pose,
                                 _ indices: [Int]) throws -> [SIMD3<Double>] {
        guard let matrices = relativeMatrices(skeleton, pose) else { throw Failure.invalidPose }
        return indices.map { index in
            let value = matrices[index].columns.3
            return SIMD3<Double>(Double(value.x), Double(value.y), Double(value.z))
        }
    }
}
