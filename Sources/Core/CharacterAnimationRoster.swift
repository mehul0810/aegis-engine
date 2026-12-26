/// One bounded, owner-serialized active character set. Clip/skin assets
/// remain immutable; actor playback and render identity are independent.
public struct CharacterAnimationRoster: Sendable {
    public struct Rig: Sendable {
        public let id: UInt64
        public let skin: SkinBinding
        public let clips: [SkeletalClip]

        public init(id: UInt64, skin: SkinBinding, clips: [SkeletalClip]) {
            self.id = id
            self.skin = skin
            self.clips = clips
        }
    }

    /// The consumer owns the lifetime generation. A replacement must use
    /// a new generation even if it reuses the same numeric actor ID.
    public struct Actor: Hashable, Sendable {
        public let id: UInt64
        public let generation: UInt64

        public init(id: UInt64, generation: UInt64) {
            self.id = id
            self.generation = generation
        }
    }

    public struct Transition: Sendable {
        public let clip: Int
        public let offsetSeconds: Double
        public let wrap: SkeletalClip.Wrap
        public let fadeSeconds: Double

        public init(clip: Int, offsetSeconds: Double = 0, wrap: SkeletalClip.Wrap = .loop, fadeSeconds: Double) {
            self.clip = clip
            self.offsetSeconds = offsetSeconds
            self.wrap = wrap
            self.fadeSeconds = fadeSeconds
        }
    }

    public enum Motion: Sendable {
        case elapsed
        case travel(distanceMetres: Double, metresPerCycle: Double)
    }

    public struct Update: Sendable {
        public let actor: Actor
        public let motion: Motion
        public let transition: Transition?

        public init(actor: Actor, motion: Motion = .elapsed, transition: Transition? = nil) {
            self.actor = actor
            self.motion = motion
            self.transition = transition
        }
    }

    public struct Character: Sendable {
        public let actor: Actor
        public let meshIdentifier: SceneRenderIdentifier
        public let skin: SkinBinding
        public let previousPose: Skeleton.Pose
        public let currentPose: Skeleton.Pose
        public let clipIndex: Int
        public let clipTime: Double
    }

    public struct Snapshot: Sendable {
        public let completedTicks: UInt64
        public let characters: [Character]
        public let activeJoints: Int
    }

    public enum Failure: Error, Equatable {
        case budget, invalidRig, duplicateRig, invalidIdentity, duplicateActor
        case duplicateMesh, unknownRig, staleActor, staleTick, invalidStep
        case missingUpdate, duplicateUpdate
        case invalidTransition(actorID: UInt64), invalidPose(actorID: UInt64)
    }

    private struct Entry: Sendable {
        let actor: Actor
        let meshIdentifier: SceneRenderIdentifier
        let rig: Rig
        var player: SkeletalClipPlayer
        var previous: Skeleton.Pose
    }

    private let rigs: [UInt64: Rig]
    private let maximumActors: Int
    private let maximumActiveJoints: Int
    private var active: [UInt64: Entry] = [:]
    public private(set) var completedTicks: UInt64 = 0
    public private(set) var activeJoints: Int = 0

    public init(rigs: [Rig], maximumActors: Int, maximumActiveJoints: Int, maximumSourceKeyframes: Int) throws {
        guard (1...16).contains(rigs.count), (1...64).contains(maximumActors),
              (1...16_384).contains(maximumActiveJoints), (1...65_536).contains(maximumSourceKeyframes) else {
            throw Failure.budget
        }
        var table: [UInt64: Rig] = [:]
        var remaining = maximumSourceKeyframes
        for rig in rigs {
            guard rig.id != 0, (1...256).contains(rig.skin.skeleton.joints.count),
                  (1...32).contains(rig.clips.count), rig.clips.allSatisfy({ $0.matches(rig.skin.skeleton) }) else {
                throw Failure.invalidRig
            }
            guard table.updateValue(rig, forKey: rig.id) == nil else { throw Failure.duplicateRig }
            for clip in rig.clips {
                guard clip.keyframeCount <= remaining else { throw Failure.budget }
                remaining -= clip.keyframeCount
            }
        }
        self.rigs = table
        self.maximumActors = maximumActors
        self.maximumActiveJoints = maximumActiveJoints
    }

    /// Admit one actor with a distinct geometry identity. Two actors may
    /// use the same template but must not share a mutable rendered mesh ID.
    public mutating func spawn(_ actor: Actor, rigID: UInt64, meshIdentifier: SceneRenderIdentifier,
                               initialClip: Int = 0, wrap: SkeletalClip.Wrap = .loop) throws {
        guard actor.id != 0, actor.generation != 0 else { throw Failure.invalidIdentity }
        guard active[actor.id] == nil else { throw Failure.duplicateActor }
        guard !active.values.contains(where: { $0.meshIdentifier == meshIdentifier }) else { throw Failure.duplicateMesh }
        guard let rig = rigs[rigID] else { throw Failure.unknownRig }
        let joints = rig.skin.skeleton.joints.count
        guard active.count < maximumActors, joints <= maximumActiveJoints - activeJoints else { throw Failure.budget }
        guard let player = SkeletalClipPlayer(skeleton: rig.skin.skeleton, clips: rig.clips,
            initialIndex: initialClip, wrap: wrap, maximumClips: 32, maximumKeyframes: 65_536),
              rig.skin.palette(for: player.pose) != nil else { throw Failure.invalidPose(actorID: actor.id) }
        active[actor.id] = .init(actor: actor, meshIdentifier: meshIdentifier, rig: rig,
                                 player: player, previous: player.pose)
        activeJoints += joints
    }

    public mutating func remove(_ actor: Actor) throws {
        guard let entry = active[actor.id], entry.actor == actor else { throw Failure.staleActor }
        active.removeValue(forKey: actor.id)
        activeJoints -= entry.rig.skin.skeleton.joints.count
    }

    /// Replace an active lifetime and optional rig/mesh selection atomically.
    /// A stale old lifetime or failed candidate leaves the original clip,
    /// pose, mesh identity, tick and joint budget untouched. The replacement
    /// keeps the same actor ID and uses a strictly newer generation. Its
    /// previous pose equals its initial pose; consumers retire the old
    /// render/deformation history using the new lifetime identity.
    public mutating func replace(_ expected: Actor, with replacement: Actor,
                                 rigID: UInt64, meshIdentifier: SceneRenderIdentifier,
                                 initialClip: Int = 0, wrap: SkeletalClip.Wrap = .loop) throws {
        guard expected.id == replacement.id, replacement.generation > expected.generation else {
            throw Failure.invalidIdentity
        }
        var staged = self
        try staged.remove(expected)
        try staged.spawn(replacement, rigID: rigID, meshIdentifier: meshIdentifier,
                         initialClip: initialClip, wrap: wrap)
        self = staged
    }

    /// Advance every active player's authoritative clip phase once. A
    /// refused update leaves the complete set and its previous poses
    /// unchanged. The game's clip event cursors and controller stay separate.
    public mutating func advance(expectedTick: UInt64, seconds: Double, updates: [Update]) throws -> Snapshot {
        guard expectedTick == completedTicks, completedTicks < UInt64.max else { throw Failure.staleTick }
        guard (0.000_001...0.1).contains(seconds) else { throw Failure.invalidStep }
        guard updates.count == active.count else { throw Failure.missingUpdate }
        var seen = Set<UInt64>()
        var staged = active
        for update in updates.sorted(by: { $0.actor.id < $1.actor.id }) {
            guard seen.insert(update.actor.id).inserted else { throw Failure.duplicateUpdate }
            guard var entry = staged[update.actor.id], entry.actor == update.actor else { throw Failure.staleActor }
            entry.previous = entry.player.pose
            if let transition = update.transition {
                guard entry.player.play(transition.clip, at: transition.offsetSeconds,
                    wrap: transition.wrap, fadeSeconds: transition.fadeSeconds) else {
                    throw Failure.invalidTransition(actorID: update.actor.id)
                }
                // Explicit cuts have no previous deformation correspondence.
                if transition.fadeSeconds == 0 { entry.previous = entry.player.pose }
            }
            let advanced: Bool
            switch update.motion {
            case .elapsed:
                advanced = entry.player.advance(seconds: seconds)
            case let .travel(distance, cycle):
                advanced = entry.player.advance(seconds: seconds, distanceMetres: distance, metresPerCycle: cycle)
            }
            guard advanced, entry.rig.skin.palette(for: entry.player.pose) != nil else {
                throw Failure.invalidPose(actorID: update.actor.id)
            }
            staged[update.actor.id] = entry
        }
        active = staged
        completedTicks += 1
        return snapshot()
    }

    public func snapshot() -> Snapshot {
        let result = active.keys.sorted().compactMap { id -> Character? in
            guard let entry = active[id] else { return nil }
            return .init(actor: entry.actor, meshIdentifier: entry.meshIdentifier, skin: entry.rig.skin,
                         previousPose: entry.previous, currentPose: entry.player.pose,
                         clipIndex: entry.player.index, clipTime: entry.player.timeSeconds)
        }
        return .init(completedTicks: completedTicks, characters: result, activeJoints: activeJoints)
    }
}
