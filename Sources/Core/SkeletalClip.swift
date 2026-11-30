import simd

/// Local joint transform tracks. Playback time and blending between clips belong to the caller.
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
    private let tracks: [Track]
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
        let rotation = simd_slerp(simd_quatf(vector: left.transform.rotationXYZW),
                                  simd_quatf(vector: right.transform.rotationXYZW), weight)
        let translation = left.transform.translation * (1 - weight) + right.transform.translation * weight
        let scale = left.transform.scale * (1 - weight) + right.transform.scale * weight
        return Skeleton.Transform(translation: translation, rotationXYZW: rotation.vector, scale: scale)
    }
}
