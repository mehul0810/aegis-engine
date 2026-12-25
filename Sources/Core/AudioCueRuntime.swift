/// Optional, generation-scoped resident cue runtime for a serialized game
/// executor. Uses AudioCueMixer's existing spatial admission and bus policy.
/// No file I/O, device, callback, decoding or background work is owned here.
public struct AudioCueRuntime: Sendable {
    public static let maximumPending = 64

    public enum Phase: Equatable, Sendable { case active, paused, disconnected, closed }
    public enum Failure: Error, Equatable {
        case invalidConfiguration, inactive, staleGeneration, staleEvent, unknownClip, invalidGain, invalidDrain
    }

    public struct Catalog: Sendable {
        public static let maximumClips = 64
        public static let maximumBytes = maximumClips * 48_000 * MemoryLayout<Float>.stride
        fileprivate let clips: [UInt64: AudioCueMixer.Clip]
        public let logicalBytes: Int

        /// Every clip is already validated PCM. The caller must separately
        /// bound its decode/ingestion and shared residency before creating it.
        public init?(clips: [UInt64: AudioCueMixer.Clip], maximumLogicalBytes: Int) {
            guard (1...Self.maximumClips).contains(clips.count),
                  (1...Self.maximumBytes).contains(maximumLogicalBytes), !clips.keys.contains(0) else { return nil }
            var size = 0
            for clip in clips.values {
                guard clip.logicalSampleBytes <= maximumLogicalBytes - size else { return nil }
                size += clip.logicalSampleBytes
            }
            self.clips = clips
            logicalBytes = size
        }
    }

    public enum Placement: Sendable {
        case stereo(SIMD2<Float>)
        case spatial(SpatialAudioCue)
    }

    public struct Event: Sendable {
        public let generation: UInt64
        public let sequence: UInt64
        public let clipID: UInt64
        public let placement: Placement
        public let priority: UInt8
        public let bus: AudioMixBus
        public let important: Bool

        public init(generation: UInt64, sequence: UInt64, clipID: UInt64, placement: Placement,
                    priority: UInt8, bus: AudioMixBus = .effects, important: Bool = false) {
            self.generation = generation
            self.sequence = sequence
            self.clipID = clipID
            self.placement = placement
            self.priority = priority
            self.bus = bus
            self.important = important
        }
    }

    public enum QueueAdmission: Equatable, Sendable {
        case queued, replaced(sequence: UInt64), refused
    }

    public struct Receipt: Equatable, Sendable {
        public let sequence: UInt64
        public let voiceAdmission: AudioCueMixer.Admission
    }

    private let pendingLimit: Int
    private var mixer: AudioCueMixer
    private var catalog: Catalog?
    private var pending: [Event] = []
    private var latestSequence: UInt64 = 0
    public private(set) var generation: UInt64
    public private(set) var phase: Phase = .active

    public var pendingCount: Int { pending.count }
    public var activeVoices: Int { mixer.activeVoices }
    public var residentLogicalBytes: Int { catalog?.logicalBytes ?? 0 }
    /// Counts a borrowed clip once per admitted voice, not extra allocation.
    public var activeVoiceLogicalBytes: Int { mixer.logicalSampleBytes }
    public var mixLevels: AudioBusLevels? { mixer.mixLevels }

    public init(generation: UInt64, catalog: Catalog, maximumVoices: Int, maximumPending: Int) throws {
        guard generation != 0, (1...Self.maximumPending).contains(maximumPending) else {
            throw Failure.invalidConfiguration
        }
        self.generation = generation
        self.catalog = catalog
        self.pendingLimit = maximumPending
        mixer = try AudioCueMixer(maximumVoices: maximumVoices)
        pending.reserveCapacity(maximumPending)
    }

    public mutating func configureMix(profile: AudioMixProfile, levels: AudioBusLevels? = nil) {
        guard phase != .closed else { return }
        mixer.configureMix(profile: profile, levels: levels)
    }

    /// Events are strictly increasing in a generation. A well-formed
    /// capacity-refused event consumes its sequence; it must not replay later.
    /// At pressure a strictly higher priority event replaces the oldest
    /// lowest-priority pending entry. Invalid input does not consume sequence.
    public mutating func enqueue(_ event: Event) throws -> QueueAdmission {
        guard phase == .active, let catalog else { throw Failure.inactive }
        guard event.generation == generation else { throw Failure.staleGeneration }
        guard event.sequence > latestSequence else { throw Failure.staleEvent }
        guard catalog.clips[event.clipID] != nil else { throw Failure.unknownClip }
        if case let .stereo(gain) = event.placement {
            guard (0...1).contains(gain.x), (0...1).contains(gain.y) else { throw Failure.invalidGain }
        }
        latestSequence = event.sequence
        if pending.count == pendingLimit {
            var victim = pending.startIndex
            for index in pending.indices where pending[index].priority < pending[victim].priority {
                victim = index
            }
            guard event.priority > pending[victim].priority else { return .refused }
            let removed = pending.remove(at: victim).sequence
            pending.append(event)
            return .replaced(sequence: removed)
        }
        pending.append(event)
        return .queued
    }

    /// Bounded synchronous simulation-side admission; voice pressure is
    /// handled by the existing mixer, not a parallel voice scheduler.
    public mutating func drain(maximumEvents: Int) throws -> [Receipt] {
        guard phase == .active, let catalog else { throw Failure.inactive }
        guard (1...Self.maximumPending).contains(maximumEvents) else { throw Failure.invalidDrain }
        var receipts = [Receipt]()
        for _ in 0..<min(maximumEvents, pending.count) {
            let event = pending[0]
            guard let clip = catalog.clips[event.clipID] else { throw Failure.unknownClip }
            let admission: AudioCueMixer.Admission
            switch event.placement {
            case let .stereo(gain):
                admission = try mixer.play(clip, gain: gain, priority: event.priority,
                                            bus: event.bus, important: event.important)
            case let .spatial(cue):
                admission = mixer.play(clip, spatial: cue, priority: event.priority,
                                       bus: event.bus, important: event.important)
            }
            pending.removeFirst()
            receipts.append(Receipt(sequence: event.sequence, voiceAdmission: admission))
        }
        return receipts
    }

    /// Existing synchronous reference output, never a realtime callback.
    /// Inactive states do not advance playback or allocate a silent block.
    public mutating func render(frames: Int) throws -> [SIMD2<Float>]? {
        guard phase == .active else { return nil }
        return try mixer.render(frames: frames)
    }

    /// Freeze already admitted cursors, discard not-yet-admitted cues. No
    /// enqueue is accepted until the host explicitly resumes.
    @discardableResult
    public mutating func pause() -> Bool {
        guard phase == .active else { return false }
        pending.removeAll(keepingCapacity: true)
        phase = .paused
        return true
    }

    @discardableResult
    public mutating func resume() -> Bool {
        guard phase == .paused else { return false }
        phase = .active
        return true
    }

    /// Unload the local generation's catalog and voices before a replacement
    /// device/scene is admitted. Mixer user settings remain intact.
    public mutating func disconnect() {
        guard phase == .active || phase == .paused else { return }
        retire()
        phase = .disconnected
    }

    public mutating func reconnect(generation next: UInt64, catalog replacement: Catalog) throws {
        guard phase == .disconnected else { throw Failure.inactive }
        guard next > generation else { throw Failure.staleGeneration }
        generation = next
        catalog = replacement
        latestSequence = 0
        phase = .active
    }

    public mutating func close() {
        retire()
        phase = .closed
    }

    private mutating func retire() {
        pending.removeAll(keepingCapacity: true)
        mixer.stopAll()
        catalog = nil
    }
}
