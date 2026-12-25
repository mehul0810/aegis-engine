import AegisAssets
import AegisCore
import Foundation

extension CharacterLabAsset {
    /// Bake all local channels, including IK, to the existing clip format. The
    /// interruption is captured mid-fade, when restoring time alone is insufficient.
    func take(_ scenario: CharacterLabScenario) throws -> SkeletalClip {
        let poses = try (0..<96).map { try motorPose(tick: $0, scenario: scenario) }
        let tracks = rig.joints.indices.map { index in
            SkeletalClip.Track(jointIndex: index, keyframes: poses.enumerated().map {
                SkeletalClip.Keyframe(timeSeconds: Double($0.offset) / 24, transform: $0.element.locals[index])
            })
        }
        guard let clip = SkeletalClip(skeleton: rig, durationSeconds: 4, tracks: tracks, maximumKeyframes: 3072)
        else { throw Failure.invalidPose }
        return clip
    }

    enum SaveMode {
        case memory, record(URL), restore(URL)
        var label: String {
            switch self {
            case .memory: "memory"
            case .record: "record"
            case .restore: "restore"
            }
        }
    }

    func replay(_ mode: SaveMode) throws -> [Skeleton.Pose] {
        let clips = try [take(.anatomy), take(.interaction)]
        guard let budget = SkeletalPlaybackCheckpointBudget(maximumBytes: 4096, maximumJoints: 32,
            maximumClips: 2, maximumKeyframes: 6144, maximumIdentityJointVisits: 96),
              let initial = SkeletalClipPlayer(skeleton: rig, clips: clips, wrap: .clamp,
                                              maximumClips: 2, maximumKeyframes: 6144)
        else { throw Failure.invalidPose }
        var reference = initial, restored = initial
        var result = [Skeleton.Pose]()
        for i in 0..<96 {
            if i == 25 {
                let before = reference.pose
                guard reference.play(1, at: 0.38, wrap: .clamp, fadeSeconds: 0.75),
                      before.locals == reference.pose.locals else { throw Failure.invalidPose }
            }
            if i == 34 {
                guard reference.isTransitioning else { throw Failure.invalidPose }
                let saved = try reference.checkpoint(contentID: rig.id, tick: 34, budget: budget)
                let bytes: Data
                switch mode {
                case .memory: bytes = saved
                case .record(let url):
                    do {
                        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                                attributes: [.posixPermissions: 0o700])
                    } catch { throw Failure.checkpointUnavailable }
                    let store = try CheckpointStore(directory: url)
                    try store.save(saved, validate: { guard $0 == saved else { throw Failure.invalidPose } })
                    guard try store.load() == saved else { throw Failure.invalidPose }
                    bytes = saved
                case .restore(let url):
                    guard let read = try CheckpointStore(directory: url).load(), read == saved
                    else { throw Failure.invalidPose }
                    bytes = read
                }
                do {
                    try restored.restoreCheckpoint(Data(bytes.dropLast()), contentID: rig.id, tick: 34, budget: budget)
                    throw Failure.invalidPose
                } catch SkeletalPlaybackCheckpointError.malformed {}
                guard restored.pose.locals == initial.pose.locals else { throw Failure.invalidPose }
                try restored.restoreCheckpoint(bytes, contentID: rig.id, tick: 34, budget: budget)
            }
            if i >= 34 {
                guard restored.pose.locals == reference.pose.locals, restored.index == reference.index,
                      restored.timeSeconds == reference.timeSeconds, restored.isTransitioning == reference.isTransitioning
                else { throw Failure.invalidPose }
                result.append(restored.pose)
                guard restored.advance(seconds: 1.0/24) else { throw Failure.invalidPose }
            } else {
                result.append(reference.pose)
            }
            guard reference.advance(seconds: 1.0/24) else { throw Failure.invalidPose }
        }
        return result
    }
}
