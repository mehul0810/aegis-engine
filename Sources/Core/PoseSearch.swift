import CryptoKit
import Foundation
import simd

/// Search authored clip instants against the current blended pose and one
/// desired root displacement. The existing clip player owns all playback.
public struct PoseSearch: Sendable {
    public enum Contact: Hashable, Sendable { case airborne, left, right, both }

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

    // This is a derived index over canonical candidate offsets. It never
    // changes candidate order, checkpoint identity or admission budgets.
    private enum Axis: Sendable {
        case trajectory(Int)
        case joint(Int, Int)

        func value(_ features: [SIMD3<Double>], _ displacement: SIMD2<Double>) -> Double {
            switch self {
            case let .trajectory(axis): displacement[axis]
            case let .joint(joint, axis): features[joint][axis]
            }
        }

        func value(_ candidate: Candidate) -> Double {
            value(candidate.features, candidate.displacement)
        }
    }

    private indirect enum Node: Sendable {
        case leaf([Int])
        case split(Axis, Double, Node, Node)

        /// Median partitions give at most six splits per path for 512 samples.
        /// An unsplittable bucket keeps the original exhaustive traversal.
        static func build(_ ids: [Int], _ candidates: [Candidate], _ axes: [Axis]) -> Node {
            guard ids.count > 8 else { return .leaf(ids) }
            var widest: Axis?
            var width = 0.0
            for axis in axes {
                var low = Double.infinity, high = -Double.infinity
                for id in ids {
                    let x = axis.value(candidates[id])
                    low = min(low, x)
                    high = max(high, x)
                }
                if high - low > width {
                    width = high - low
                    widest = axis
                }
            }
            guard let axis = widest else { return .leaf(ids) }
            let sorted = ids.sorted {
                let a = axis.value(candidates[$0]), b = axis.value(candidates[$1])
                return a == b ? $0 < $1 : a < b
            }
            let mid = sorted.count / 2
            return .split(axis, axis.value(candidates[sorted[mid]]),
                          build(Array(sorted[..<mid]), candidates, axes),
                          build(Array(sorted[mid...]), candidates, axes))
        }
    }

    // Pure queries cannot prune a node split on a zero-weight feature.
    // All three trees refer to the same bounded candidate table.
    private struct Bucket: Sendable {
        let combined, trajectory, pose: Node
        let count: Int
    }
    private let index: [Contact: Bucket]
    public private(set) var player: SkeletalClipPlayer
    private let skeleton: Skeleton
    private let featureJoints: [Int]
    private let candidates: [Candidate]
    private let horizonSeconds: Double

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
        var axes: [Axis] = [.trajectory(0), .trajectory(1)]
        for i in featureJoints.indices {
            for component in 0..<3 { axes.append(.joint(i, component)) }
        }
        let groups = Dictionary(grouping: candidates.indices) { candidates[$0].sample.contact }
        index = groups.mapValues { ids in
            Bucket(combined: Node.build(ids, candidates, axes),
                   trajectory: Node.build(ids, candidates, Array(axes.prefix(2))),
                   pose: Node.build(ids, candidates, Array(axes.dropFirst(2))), count: ids.count)
        }
        self.player = player
        self.skeleton = skeleton
        self.featureJoints = featureJoints
        self.candidates = candidates
        self.horizonSeconds = horizonSeconds
    }

    /// Displacement is in the same XZ axes and metres as authored root translation.
    /// Weight zero selects by pose alone. One selects by trajectory alone.
    @discardableResult
    public mutating func select(displacementXZ: SIMD2<Float>, contact: Contact,
                                trajectoryWeight: Double, fadeSeconds: Double) throws -> Sample {
        try selectMeasured(displacementXZ: displacementXZ, contact: contact,
                           trajectoryWeight: trajectoryWeight, fadeSeconds: fadeSeconds).sample
    }

    /// Same transition as select. Counts cover only exact-contact matches.
    /// They measure full score evaluations and skipped candidates, not time.
    public mutating func selectMeasured(displacementXZ: SIMD2<Float>, contact: Contact,
                                        trajectoryWeight: Double, fadeSeconds: Double) throws
        -> (sample: Sample, examined: Int, pruned: Int) {
        guard displacementXZ.x.isFinite, displacementXZ.y.isFinite, (0...1).contains(trajectoryWeight),
              fadeSeconds.isFinite, fadeSeconds >= 0 else { throw Failure.invalidQuery }
        let current = try Self.features(skeleton, player.pose, featureJoints)
        guard let group = index[contact] else { throw Failure.noCompatibleContact }
        let desired = SIMD2<Double>(displacementXZ)
        var lowest = Double.infinity
        var winner = Int.max
        var examined = 0
        func visit(_ node: Node) {
            switch node {
            case let .leaf(ids):
                examined += ids.count
                for id in ids {
                    let candidate = candidates[id]
                    let trajectory = simd_length_squared(candidate.displacement - desired)
                    var pose = 0.0
                    for i in current.indices {
                        pose += simd_length_squared(current[i] - candidate.features[i])
                    }
                    let cost = (1 - trajectoryWeight) * (pose / Double(current.count)) + trajectoryWeight * trajectory
                    if cost < lowest || (cost == lowest && id < winner) {
                        lowest = cost
                        winner = id
                    }
                }
            case let .split(axis, pivot, lower, upper):
                let delta = axis.value(current, desired) - pivot
                visit(delta < 0 ? lower : upper)
                // Every point in the opposite half is at least this far
                // along one coordinate. All omitted terms are nonnegative.
                // Preserve the score's evaluation order and visit equal bounds
                // because the other half may contain an earlier clip or time.
                let square = delta * delta
                let bound: Double
                switch axis {
                case .trajectory: bound = trajectoryWeight * square
                case .joint: bound = (1 - trajectoryWeight) * (square / Double(current.count))
                }
                if bound <= lowest { visit(delta < 0 ? upper : lower) }
            }
        }
        switch trajectoryWeight {
        case 0: visit(group.pose)
        case 1: visit(group.trajectory)
        default: visit(group.combined)
        }
        guard candidates.indices.contains(winner) else { throw Failure.invalidPose }
        let sample = candidates[winner].sample
        guard player.play(sample.clip, at: sample.timeSeconds, wrap: .clamp, fadeSeconds: fadeSeconds)
        else { throw Failure.invalidPose }
        return (sample, examined, group.count - examined)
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

    private func checkpointIdentity(budget: PoseSearchCheckpointBudget) throws -> [UInt8] {
        guard candidates.count <= budget.maximumCandidates,
              featureJoints.count <= budget.maximumFeatureVectors / candidates.count else {
            throw SkeletalPlaybackCheckpointError.bounds
        }
        var writer = SkeletalIdentityWriter()
        writer.word(0x4145475053494431) // AEGPSID1
        writer.word(horizonSeconds.bitPattern)
        writer.word(UInt64(featureJoints.count))
        for joint in featureJoints { writer.word(UInt64(joint)) }
        writer.word(UInt64(candidates.count))
        for candidate in candidates {
            writer.word(UInt64(candidate.sample.clip))
            writer.word(candidate.sample.timeSeconds.bitPattern)
            switch candidate.sample.contact {
            case .airborne: writer.word(0)
            case .left: writer.word(1)
            case .right: writer.word(2)
            case .both: writer.word(3)
            }
            writer.word(candidate.displacement.x.bitPattern)
            writer.word(candidate.displacement.y.bitPattern)
            for feature in candidate.features {
                writer.word(feature.x.bitPattern); writer.word(feature.y.bitPattern); writer.word(feature.z.bitPattern)
            }
        }
        return writer.finish()
    }

    /// Capture search configuration and its player at one completed game tick.
    /// Queries, last selected contact and controller state remain game-owned.
    /// Run outside the frame loop; the checksum detects corruption, not tampering.
    public func checkpoint(contentID: UInt64, tick: UInt64, budget: PoseSearchCheckpointBudget) throws -> Data {
        let identity = try checkpointIdentity(budget: budget)
        guard let nested = budget.nestedPlaybackBudget() else { throw SkeletalPlaybackCheckpointError.bounds }
        let playback = try player.checkpoint(contentID: contentID, tick: tick, budget: nested)
        guard player.checkpointUsesClamp,
              player.checkpointPosesSatisfy({ Self.relativeMatrices(skeleton, $0) != nil }) else {
            throw SkeletalPlaybackCheckpointError.malformed
        }
        // Bump the format when search semantics change, even if the inputs do not.
        var data = Data("AEGPOS01".utf8)
        data.append(contentsOf: identity)
        data.append(playback)
        data.append(contentsOf: SHA256.hash(data: data))
        guard data.count <= budget.maximumBytes else { throw SkeletalPlaybackCheckpointError.bounds }
        return data
    }

    /// Restore only into an equivalent search configuration. A rejected record
    /// leaves the player and its current pose unchanged.
    public mutating func restoreCheckpoint(_ data: Data, contentID: UInt64, tick: UInt64,
                                           budget: PoseSearchCheckpointBudget) throws {
        guard (194...budget.maximumBytes).contains(data.count) else { throw SkeletalPlaybackCheckpointError.bounds }
        let bytes = [UInt8](data)
        guard Array(bytes.prefix(8)) == Array("AEGPOS01".utf8),
              SHA256.hash(data: Data(bytes.dropLast(32))).elementsEqual(bytes.suffix(32)) else {
            throw SkeletalPlaybackCheckpointError.malformed
        }
        guard Array(bytes[8..<40]) == (try checkpointIdentity(budget: budget)) else {
            throw SkeletalPlaybackCheckpointError.incompatible
        }
        guard let nested = budget.nestedPlaybackBudget() else { throw SkeletalPlaybackCheckpointError.bounds }
        var restored = player
        try restored.restoreCheckpoint(Data(bytes[40..<(bytes.count - 32)]), contentID: contentID, tick: tick, budget: nested)
        guard restored.checkpointUsesClamp,
              restored.checkpointPosesSatisfy({ Self.relativeMatrices(skeleton, $0) != nil }) else {
            throw SkeletalPlaybackCheckpointError.malformed
        }
        player = restored
    }
}
