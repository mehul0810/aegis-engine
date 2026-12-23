/// Caller-selected limits for a pose-search checkpoint and its nested player.
public struct PoseSearchCheckpointBudget: Sendable {
    public static let maximumRecordBytes = 64 * 1024
    public let maximumBytes: Int
    public let maximumCandidates: Int
    public let maximumFeatureVectors: Int
    public let playback: SkeletalPlaybackCheckpointBudget

    public init?(maximumBytes: Int, maximumCandidates: Int, maximumFeatureVectors: Int,
                 playback: SkeletalPlaybackCheckpointBudget) {
        guard (194...Self.maximumRecordBytes).contains(maximumBytes), maximumCandidates > 0,
              maximumFeatureVectors > 0 else { return nil }
        self.maximumBytes = maximumBytes
        self.maximumCandidates = maximumCandidates
        self.maximumFeatureVectors = maximumFeatureVectors
        self.playback = playback
    }

    func nestedPlaybackBudget() -> SkeletalPlaybackCheckpointBudget? {
        SkeletalPlaybackCheckpointBudget(maximumBytes: min(playback.maximumBytes, maximumBytes - 72),
            maximumJoints: playback.maximumJoints, maximumClips: playback.maximumClips,
            maximumKeyframes: playback.maximumKeyframes,
            maximumIdentityJointVisits: playback.maximumIdentityJointVisits)
    }
}
