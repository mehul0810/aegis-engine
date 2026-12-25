import CryptoKit
import Foundation
import simd

/// Local joint transform tracks. The caller chooses playback times and crossfade weights.
public struct SkeletalClip: Sendable {
    public enum Wrap: Sendable {
        case clamp, loop
    }

    public struct Keyframe: Sendable {
        public let timeSeconds: Double
        public let transform: Skeleton.Transform

        public init(timeSeconds: Double, transform: Skeleton.Transform) {
            self.timeSeconds = timeSeconds
            self.transform = transform
        }
    }

    public struct Track: Sendable {
        public let jointIndex: Int
        public let keyframes: [Keyframe]

        public init(jointIndex: Int, keyframes: [Keyframe]) {
            self.jointIndex = jointIndex
            self.keyframes = keyframes
        }
    }

    public let durationSeconds: Double
    public let keyframeCount: Int
    private let skeleton: Skeleton
    package let tracks: [Track]
    private let restPose: Skeleton.Pose

    public init?(skeleton: Skeleton, durationSeconds: Double, tracks: [Track], maximumKeyframes: Int) {
        guard durationSeconds.isFinite, durationSeconds > 0,
              maximumKeyframes > 0, !tracks.isEmpty, tracks.count <= skeleton.joints.count else { return nil }
        var remaining = maximumKeyframes
        var joints = Set<Int>()
        for track in tracks {
            guard skeleton.joints.indices.contains(track.jointIndex), joints.insert(track.jointIndex).inserted,
                  !track.keyframes.isEmpty, track.keyframes.count <= remaining else { return nil }
            remaining -= track.keyframes.count
            var previous = -Double.infinity
            for key in track.keyframes {
                guard key.timeSeconds > previous, (0...durationSeconds).contains(key.timeSeconds) else { return nil }
                previous = key.timeSeconds
            }
        }
        self.skeleton = skeleton
        self.durationSeconds = durationSeconds
        self.tracks = tracks
        keyframeCount = maximumKeyframes - remaining
        restPose = skeleton.restPose
    }

    /// Untracked joints stay at bind pose. A track holds its first and last keys
    /// outside its authored interval, including across any deliberate loop seam.
    public func sample(at timeSeconds: Double, wrap: Wrap = .clamp) -> Skeleton.Pose? {
        guard timeSeconds.isFinite else { return nil }
        let time: Double
        switch wrap {
        case .clamp:
            time = min(durationSeconds, max(0, timeSeconds))
        case .loop:
            let remainder = timeSeconds.truncatingRemainder(dividingBy: durationSeconds)
            let wrapped = remainder < 0 ? durationSeconds + remainder : remainder
            time = wrapped < durationSeconds ? wrapped : 0
        }
        var locals = restPose.locals
        for track in tracks {
            guard let value = Self.sample(track.keyframes, at: time) else { return nil }
            locals[track.jointIndex] = value
        }
        return skeleton.pose(localTransforms: locals)
    }

    private static func sample(_ keys: [Keyframe], at time: Double) -> Skeleton.Transform? {
        let last = keys.count - 1
        if time <= keys[0].timeSeconds { return keys[0].transform }
        if time >= keys[last].timeSeconds { return keys[last].transform }

        var lower = 0
        var upper = last
        while upper - lower > 1 {
            let middle = lower + (upper - lower) / 2
            if time < keys[middle].timeSeconds { upper = middle }
            else { lower = middle }
        }
        let left = keys[lower]
        let right = keys[upper]
        if time == left.timeSeconds { return left.transform }
        let weight = Float((time - left.timeSeconds) / (right.timeSeconds - left.timeSeconds))
        return left.transform.interpolated(to: right.transform, weight: weight)
    }
}

extension SkeletalClip {
    // Validate once when admitting a clip. IDs alone cannot distinguish stale
    // data with the same number of joints but a different bind space.
    package func matches(_ rig: Skeleton) -> Bool {
        skeleton.id == rig.id && skeleton.joints == rig.joints
    }

    package var checkpointSkeleton: Skeleton { skeleton }
}

/// One sampled destination and at most one frozen source pose. The caller
/// chooses the clip, playback time, wrapping policy and controller motion.
public struct SkeletalClipPlayer: Sendable {
    public private(set) var pose: Skeleton.Pose
    public private(set) var index: Int
    public private(set) var timeSeconds: Double = 0
    public var isTransitioning: Bool { source != nil }

    private let skeleton: Skeleton
    private let clips: [SkeletalClip]
    private var source: Skeleton.Pose?
    private var wrap: SkeletalClip.Wrap
    private var fadeSeconds: Double = 0
    private var elapsed: Double = 0

    public init?(skeleton: Skeleton, clips: [SkeletalClip], initialIndex: Int = 0,
                 wrap: SkeletalClip.Wrap = .loop, maximumClips: Int, maximumKeyframes: Int) {
        guard clips.indices.contains(initialIndex), clips.count <= maximumClips else { return nil }
        var remaining = maximumKeyframes
        for clip in clips {
            guard clip.keyframeCount <= remaining, clip.matches(skeleton) else { return nil }
            remaining -= clip.keyframeCount
        }
        guard let first = clips[initialIndex].sample(at: 0) else { return nil }
        self.skeleton = skeleton
        self.clips = clips
        self.index = initialIndex
        self.wrap = wrap
        pose = first
    }

    /// Interrupting a fade starts at the last pose actually returned. A zero
    /// duration is an explicit cut, including on reset to the same clip.
    @discardableResult
    public mutating func play(_ next: Int, at offset: Double = 0, wrap: SkeletalClip.Wrap = .loop,
                              fadeSeconds duration: Double) -> Bool {
        guard clips.indices.contains(next), duration.isFinite, duration >= 0,
              (0...clips[next].durationSeconds).contains(offset),
              let initial = clips[next].sample(at: offset, wrap: wrap) else { return false }
        index = next
        self.wrap = wrap
        source = duration > 0 ? pose : nil
        if duration == 0 { pose = initial }
        timeSeconds = wrap == .loop && offset == clips[next].durationSeconds ? 0 : offset
        elapsed = 0
        fadeSeconds = duration
        return true
    }

    // Recovery may start from an accepted external physics-derived pose.
    // Reuse the existing fade path; do not snap to the clip's first key.
    package mutating func beginRecovery(from external: Skeleton.Pose, clip: Int, at offset: Double,
                                       fadeSeconds: Double) -> Bool {
        guard fadeSeconds.isFinite, fadeSeconds > 0,
              skeleton.globalMatrices(for: external) != nil else { return false }
        var candidate = self
        candidate.pose = external
        guard candidate.play(clip, at: offset, wrap: .clamp, fadeSeconds: fadeSeconds) else { return false }
        self = candidate
        return true
    }

    /// A rejected step leaves both the published pose and playback state intact.
    @discardableResult
    public mutating func advance(seconds delta: Double) -> Bool {
        advance(sampleSeconds: delta, elapsedSeconds: delta)
    }

    /// Phase follows accepted controller travel while fades follow elapsed time.
    /// One cycle is a complete take. A blocked controller can still finish a fade.
    @discardableResult
    public mutating func advance(seconds delta: Double, distanceMetres: Double, metresPerCycle: Double) -> Bool {
        guard distanceMetres.isFinite, distanceMetres >= 0, metresPerCycle.isFinite, metresPerCycle > 0,
              delta > 0 || distanceMetres == 0 else { return false }
        let sample = distanceMetres / metresPerCycle * clips[index].durationSeconds
        return advance(sampleSeconds: sample, elapsedSeconds: delta)
    }

    private mutating func advance(sampleSeconds sample: Double, elapsedSeconds delta: Double) -> Bool {
        guard delta.isFinite, delta >= 0, sample.isFinite else { return false }
        if delta == 0 || (sample == 0 && source == nil) { return true }
        let clip = clips[index]
        let sum = timeSeconds + sample
        guard sum.isFinite, let destination = clip.sample(at: sum, wrap: wrap) else { return false }
        let progress = min(fadeSeconds, elapsed + delta)
        if let source, progress < fadeSeconds {
            let u = Float(progress / fadeSeconds)
            guard let blend = skeleton.blendedPose(from: source, to: destination, weight: u * u * (3 - 2 * u))
            else { return false }
            pose = blend
        } else {
            source = nil
            pose = destination
        }
        elapsed = progress
        timeSeconds = wrap == .loop ? sum.truncatingRemainder(dividingBy: clip.durationSeconds)
                                    : min(sum, clip.durationSeconds)
        return true
    }
}

extension SkeletalClipPlayer {
    package var checkpointUsesClamp: Bool {
        if case .clamp = wrap { return true }
        return false
    }

    package func checkpointPosesSatisfy(_ validate: (Skeleton.Pose) -> Bool) -> Bool {
        validate(pose) && (source.map(validate) ?? true)
    }

    /// Encode one player at a completed game tick. The content ID is game-owned;
    /// the record also binds the exact rig and ordered clips. Run this explicit,
    /// bounded operation outside the frame loop. The checksum detects corruption,
    /// not malicious alteration. Controller, events and renderer history are separate.
    public func checkpoint(contentID: UInt64, tick: UInt64,
                           budget: SkeletalPlaybackCheckpointBudget) throws -> Data {
        guard contentID != 0 else { throw SkeletalPlaybackCheckpointError.incompatible }
        try checkSkeletalPlaybackBudget(skeleton, clips: clips, budget: budget)
        let joints = skeleton.joints.count
        guard let jointWord = UInt32(exactly: joints), let indexWord = UInt32(exactly: index),
              budget.maximumBytes >= 122,
              source == nil || joints <= (budget.maximumBytes - 122) / 40,
              skeleton.globalMatrices(for: pose) != nil,
              source.map({ skeleton.globalMatrices(for: $0) != nil }) ?? true else {
            throw SkeletalPlaybackCheckpointError.bounds
        }
        let identity = try skeletalPlaybackIdentity(skeleton, clips: clips, budget: budget)
        var data = Data("AEGSKP01".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
        }
        append(contentID); append(tick)
        data.append(contentsOf: identity)
        append(jointWord); append(indexWord)
        switch wrap { case .clamp: data.append(0); case .loop: data.append(1) }
        data.append(source == nil ? 0 : 1)
        append(timeSeconds.bitPattern)
        append((source == nil ? 0 : fadeSeconds).bitPattern)
        append((source == nil ? 0 : elapsed).bitPattern)
        if let source {
            for transform in source.locals {
                for scalar in [transform.translation.x, transform.translation.y, transform.translation.z,
                               transform.rotationXYZW.x, transform.rotationXYZW.y, transform.rotationXYZW.z,
                               transform.rotationXYZW.w, transform.scale.x, transform.scale.y, transform.scale.z] {
                    append(scalar.bitPattern)
                }
            }
        }
        data.append(contentsOf: SHA256.hash(data: data))
        guard data.count <= budget.maximumBytes else { throw SkeletalPlaybackCheckpointError.bounds }
        return data
    }

    /// Validate completely before changing the player. The caller must restore
    /// controller and event state separately at the same tick.
    public mutating func restoreCheckpoint(_ data: Data, contentID: UInt64, tick: UInt64,
                                           budget: SkeletalPlaybackCheckpointBudget) throws {
        guard (122...budget.maximumBytes).contains(data.count) else { throw SkeletalPlaybackCheckpointError.bounds }
        let bytes = [UInt8](data)
        guard Array(bytes.prefix(8)) == Array("AEGSKP01".utf8),
              SHA256.hash(data: Data(bytes.dropLast(32))).elementsEqual(bytes.suffix(32)) else {
            throw SkeletalPlaybackCheckpointError.malformed
        }
        var offset = 8
        func read(_ count: Int) -> UInt64 {
            defer { offset += count }
            return bytes[offset..<(offset + count)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        guard contentID != 0, read(8) == contentID, read(8) == tick else {
            throw SkeletalPlaybackCheckpointError.incompatible
        }
        let identity = Array(bytes[offset..<(offset + 32)]); offset += 32
        let jointCount = read(4), selected = read(4)
        let wrapTag = read(1), sourceTag = read(1)
        let time = Double(bitPattern: read(8)), duration = Double(bitPattern: read(8))
        let progress = Double(bitPattern: read(8))
        guard jointCount == UInt64(skeleton.joints.count), selected < UInt64(clips.count),
              wrapTag <= 1, sourceTag <= 1 else { throw SkeletalPlaybackCheckpointError.malformed }
        let joints = skeleton.joints.count
        guard joints <= budget.maximumJoints,
              sourceTag == 0 || joints <= (budget.maximumBytes - 122) / 40,
              data.count == 122 + (sourceTag == 1 ? joints * 40 : 0) else {
            throw SkeletalPlaybackCheckpointError.bounds
        }
        guard identity == (try skeletalPlaybackIdentity(skeleton, clips: clips, budget: budget)) else {
            throw SkeletalPlaybackCheckpointError.incompatible
        }
        let chosen = Int(selected), clip = clips[Int(selected)]
        let restoredWrap: SkeletalClip.Wrap = wrapTag == 0 ? .clamp : .loop
        guard time.isFinite, time >= 0, (wrapTag == 0 ? time <= clip.durationSeconds : time < clip.durationSeconds),
              duration.isFinite, progress.isFinite,
              (sourceTag == 0 ? duration.bitPattern == 0 && progress.bitPattern == 0
                              : duration > 0 && progress >= 0 && progress < duration),
              let destination = clip.sample(at: time, wrap: restoredWrap) else {
            throw SkeletalPlaybackCheckpointError.malformed
        }
        var restoredSource: Skeleton.Pose?
        if sourceTag == 1 {
            var locals: [Skeleton.Transform] = []
            locals.reserveCapacity(joints)
            for _ in 0..<joints {
                func scalar() -> Float { Float(bitPattern: UInt32(read(4))) }
                let translation = SIMD3<Float>(scalar(), scalar(), scalar())
                let rotation = SIMD4<Float>(scalar(), scalar(), scalar(), scalar())
                let scale = SIMD3<Float>(scalar(), scalar(), scalar())
                guard let value = Skeleton.Transform(checkpointTranslation: translation, rotationXYZW: rotation, scale: scale)
                else { throw SkeletalPlaybackCheckpointError.malformed }
                locals.append(value)
            }
            guard let value = skeleton.pose(localTransforms: locals), skeleton.globalMatrices(for: value) != nil else {
                throw SkeletalPlaybackCheckpointError.malformed
            }
            restoredSource = value
        }
        let restoredPose: Skeleton.Pose
        if let restoredSource {
            let u = Float(progress / duration)
            guard let value = skeleton.blendedPose(from: restoredSource, to: destination, weight: u * u * (3 - 2 * u))
            else { throw SkeletalPlaybackCheckpointError.malformed }
            restoredPose = value
        } else { restoredPose = destination }
        guard skeleton.globalMatrices(for: restoredPose) != nil else { throw SkeletalPlaybackCheckpointError.malformed }
        var candidate = self
        candidate.index = chosen; candidate.wrap = restoredWrap; candidate.timeSeconds = time
        candidate.source = restoredSource; candidate.fadeSeconds = duration; candidate.elapsed = progress
        candidate.pose = restoredPose
        self = candidate
    }
}

extension SkeletalClip {
    /// Transfer a rigid take between compatible rigs with different segment
    /// lengths. Joint IDs, order, parents and local bone axes must match.
    /// Motion is relative to each bind pose. Local translation deltas stay
    /// in metres. The caller refits contacts after sampling the new take.
    public func retargeted(to target: Skeleton, maximumJoints: Int, maximumKeyframes: Int) -> Self? {
        guard skeleton.joints.count <= maximumJoints, keyframeCount <= maximumKeyframes,
              skeleton.joints.count == target.joints.count,
              skeleton.id != target.id || skeleton.joints == target.joints else { return nil }
        let one = SIMD3<Float>(repeating: 1)
        for (source, destination) in zip(skeleton.joints, target.joints) {
            guard source.id == destination.id, source.parentIndex == destination.parentIndex,
                  source.restLocal.scale == one, destination.restLocal.scale == one else { return nil }
            if source.parentIndex != nil {
                let a = source.restLocal.translation, b = destination.restLocal.translation
                if a != b {
                    guard simd_length(a).isFinite, simd_length(b).isFinite,
                          simd_length(a) > 0, simd_length(b) > 0,
                          simd_distance(simd_normalize(a), simd_normalize(b)) < 0.0001 else { return nil }
                }
            }
        }

        var output: [Track] = []
        output.reserveCapacity(tracks.count)
        for track in tracks {
            let joint = track.jointIndex
            let source = skeleton.joints[joint].restLocal
            let destination = target.joints[joint].restLocal
            let toBind = simd_quatf(vector: destination.rotationXYZW)
                * simd_quatf(vector: source.rotationXYZW).inverse
            var keys: [Keyframe] = []
            keys.reserveCapacity(track.keyframes.count)
            for key in track.keyframes {
                let pose = key.transform
                let offset = pose.translation - source.translation
                let rotation = toBind * simd_quatf(vector: pose.rotationXYZW)
                guard pose.scale == one,
                      let local = Skeleton.Transform(translation: destination.translation + offset,
                                                     rotationXYZW: rotation.vector) else { return nil }
                keys.append(.init(timeSeconds: key.timeSeconds, transform: local))
            }
            output.append(.init(jointIndex: joint, keyframes: keys))
        }
        return Self(skeleton: target, durationSeconds: durationSeconds, tracks: output,
                    maximumKeyframes: maximumKeyframes)
    }
}
