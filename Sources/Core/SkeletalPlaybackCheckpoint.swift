import CryptoKit
import Foundation

/// Caller-selected limits for explicit playback serialization and content identity work.
public struct SkeletalPlaybackCheckpointBudget: Sendable {
    public static let maximumRecordBytes = 64 * 1024
    public let maximumBytes: Int
    public let maximumJoints: Int
    public let maximumClips: Int
    public let maximumKeyframes: Int
    public let maximumIdentityJointVisits: Int

    public init?(maximumBytes: Int, maximumJoints: Int, maximumClips: Int, maximumKeyframes: Int,
                 maximumIdentityJointVisits: Int) {
        guard (122...Self.maximumRecordBytes).contains(maximumBytes), maximumJoints > 0,
              maximumClips > 0, maximumKeyframes > 0, maximumIdentityJointVisits > 0 else { return nil }
        self.maximumBytes = maximumBytes
        self.maximumJoints = maximumJoints
        self.maximumClips = maximumClips
        self.maximumKeyframes = maximumKeyframes
        self.maximumIdentityJointVisits = maximumIdentityJointVisits
    }
}

public enum SkeletalPlaybackCheckpointError: Error, Equatable, Sendable {
    case bounds, malformed, incompatible
}

/// Hash a bounded canonical stream without retaining the clip set a second time.
private struct SkeletalIdentityWriter {
    private var hash = SHA256()
    private var buffer = Data()

    mutating func word(_ value: UInt64) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { buffer.append(contentsOf: $0) }
        if buffer.count >= 4096 { hash.update(data: buffer); buffer.removeAll(keepingCapacity: true) }
    }

    mutating func transform(_ value: Skeleton.Transform) {
        for scalar in [value.translation.x, value.translation.y, value.translation.z,
                       value.rotationXYZW.x, value.rotationXYZW.y, value.rotationXYZW.z, value.rotationXYZW.w,
                       value.scale.x, value.scale.y, value.scale.z] { word(UInt64(scalar.bitPattern)) }
    }

    mutating func finish() -> [UInt8] {
        hash.update(data: buffer)
        return Array(hash.finalize())
    }
}

func checkSkeletalPlaybackBudget(_ skeleton: Skeleton, clips: [SkeletalClip],
                                 budget: SkeletalPlaybackCheckpointBudget) throws {
    guard skeleton.joints.count <= budget.maximumJoints, clips.count <= budget.maximumClips,
          UInt32(exactly: skeleton.joints.count) != nil, UInt32(exactly: clips.count) != nil,
          skeleton.joints.count <= budget.maximumIdentityJointVisits / (clips.count + 1) else {
        throw SkeletalPlaybackCheckpointError.bounds
    }
    var remaining = budget.maximumKeyframes
    for clip in clips {
        guard clip.keyframeCount <= remaining else { throw SkeletalPlaybackCheckpointError.bounds }
        remaining -= clip.keyframeCount
    }
}

func skeletalPlaybackIdentity(_ skeleton: Skeleton, clips: [SkeletalClip],
                              budget: SkeletalPlaybackCheckpointBudget) throws -> [UInt8] {
    try checkSkeletalPlaybackBudget(skeleton, clips: clips, budget: budget)
    var writer = SkeletalIdentityWriter()
    writer.word(0x414547534b494431) // AEGSKID1
    func writeSkeleton(_ rig: Skeleton) {
        writer.word(rig.id)
        writer.word(UInt64(rig.joints.count))
        for joint in rig.joints {
            writer.word(UInt64(joint.id))
            writer.word(joint.parentIndex.map(UInt64.init) ?? UInt64.max)
            writer.transform(joint.restLocal)
        }
    }
    writeSkeleton(skeleton)
    writer.word(UInt64(clips.count))
    for clip in clips {
        writeSkeleton(clip.checkpointSkeleton)
        writer.word(clip.durationSeconds.bitPattern)
        writer.word(UInt64(clip.tracks.count))
        for track in clip.tracks {
            writer.word(UInt64(track.jointIndex))
            writer.word(UInt64(track.keyframes.count))
            for key in track.keyframes {
                writer.word(key.timeSeconds.bitPattern)
                writer.transform(key.transform)
            }
        }
    }
    return writer.finish()
}
