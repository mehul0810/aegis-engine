/// A single owner's synchronous mix of short, resident sound effects.
/// Pull stereo PCM in simulation or offline work. Calls may allocate and
/// release storage. Keep these calls off real-time audio callbacks.
public struct AudioCueMixer: Sendable {
    public enum Failure: Error, Equatable {
        case voiceLimit, sampleRate, clipLength, invalidSample, invalidGain, blockLength
    }
    public enum Admission: Equatable, Sendable { case started, replaced, refused }

    /// Normalized mono PCM, at most one second at 48 kHz.
    public struct Clip: Sendable {
        fileprivate let samples: [Float]
        public var logicalSampleBytes: Int { samples.count * MemoryLayout<Float>.stride }

        public init(monoSamples: [Float], sampleRate: Int) throws {
            guard sampleRate == 48_000 else { throw Failure.sampleRate }
            guard (1...48_000).contains(monoSamples.count) else { throw Failure.clipLength }
            guard monoSamples.allSatisfy({ $0.isFinite && (-1...1).contains($0) })
            else { throw Failure.invalidSample }
            // Avoid retaining a caller's oversized, partially filled buffer.
            samples = monoSamples.withUnsafeBufferPointer { Array($0) }
        }
    }

    private struct Voice: Sendable {
        let clip: Clip
        let gain: SIMD2<Float>
        let priority: UInt8
        let rate: Double
        let bus: AudioMixBus
        let important: Bool
        var cursor: Double = 0
    }

    private let maximumVoices: Int
    private var voices: [Voice] = []
    private var mixPolicy: AudioMixPolicy?
    public var activeVoices: Int { voices.count }

    /// Counts a shared clip once per voice. Excludes allocator and array overhead.
    public var logicalSampleBytes: Int {
        voices.reduce(0) { $0 + $1.clip.samples.count * MemoryLayout<Float>.stride }
    }

    public init(maximumVoices: Int) throws {
        guard (1...16).contains(maximumVoices) else { throw Failure.voiceLimit }
        self.maximumVoices = maximumVoices
        voices.reserveCapacity(maximumVoices)
    }

    /// Enables the optional routed mix, retaining existing voices and their
    /// cursors. Changing the profile does not discard existing user levels
    /// or reset an in-progress duck envelope. The legacy default is unchanged.
    public mutating func configureMix(profile: AudioMixProfile, levels: AudioBusLevels? = nil) {
        if var policy = mixPolicy {
            policy.profile = profile
            if let levels { policy.levels = levels }
            mixPolicy = policy
        } else {
            mixPolicy = AudioMixPolicy(profile: profile, levels: levels ?? .unity)
        }
    }

    /// Persist these separately from the output device and optional profile.
    public var mixLevels: AudioBusLevels? { mixPolicy?.levels }
    public var mixBackgroundGain: Double? { mixPolicy?.backgroundGain }

    /// Linear left/right gains. At capacity a strictly higher priority cue
    /// replaces the oldest voice among those at the lowest priority.
    public mutating func play(_ clip: Clip, gain: SIMD2<Float>, priority: UInt8) throws -> Admission {
        try play(clip, gain: gain, priority: priority, bus: .effects)
    }

    /// Importance affects gain reservation and background ducking only.
    /// Voice admission still follows the existing independent priority rule.
    public mutating func play(_ clip: Clip, gain: SIMD2<Float>, priority: UInt8,
                              bus: AudioMixBus, important: Bool = false) throws -> Admission {
        guard gain.x.isFinite, gain.y.isFinite, (0...1).contains(gain.x), (0...1).contains(gain.y)
        else { throw Failure.invalidGain }
        return admit(clip, gain: gain, rate: 1, priority: priority, bus: bus, important: important)
    }

    /// Fixed for the lifetime of this one-shot. Supply band-limited source
    /// material appropriate to the requested rate when pitching up.
    public mutating func play(_ clip: Clip, spatial cue: SpatialAudioCue, priority: UInt8) -> Admission {
        play(clip, spatial: cue, priority: priority, bus: .effects)
    }

    public mutating func play(_ clip: Clip, spatial cue: SpatialAudioCue, priority: UInt8,
                              bus: AudioMixBus, important: Bool = false) -> Admission {
        admit(clip, gain: cue.gain, rate: Double(cue.playbackRate), priority: priority,
              bus: bus, important: important)
    }

    private mutating func admit(_ clip: Clip, gain: SIMD2<Float>, rate: Double, priority: UInt8,
                                bus: AudioMixBus, important: Bool) -> Admission {
        let full = voices.count == maximumVoices
        if full {
            guard let victim = voices.indices.min(by: { voices[$0].priority < voices[$1].priority }),
                  voices[victim].priority < priority else { return .refused }
            voices.remove(at: victim)
        }
        voices.append(Voice(clip: clip, gain: gain, priority: priority, rate: rate, bus: bus, important: important))
        return full ? .replaced : .started
    }

    /// Sum the existing voices and release completed ones. Without a profile,
    /// clamp the final channels to ±1. Invalid pulls leave all state intact.
    public mutating func render(frames: Int) throws -> [SIMD2<Float>] {
        guard (1...1024).contains(frames) else { throw Failure.blockLength }
        if var policy = mixPolicy {
            let output = renderRouted(frames: frames, policy: &policy)
            mixPolicy = policy
            return output
        }
        var output = [SIMD2<Float>](repeating: .zero, count: frames)
        for index in voices.indices {
            let voice = voices[index]
            let samples = voice.clip.samples
            // Fixed rate implies an integral cursor for the entire voice.
            // Keep normal playback on its original single-tap loop.
            if voice.rate == 1 {
                let first = Int(voice.cursor)
                let count = min(frames, samples.count - first)
                for i in 0..<count {
                    output[i] += voice.gain * samples[first + i]
                }
                voices[index].cursor += Double(count)
                continue
            }
            var cursor = voice.cursor
            for i in output.indices {
                let source = Int(cursor)
                guard source < samples.count else { break }
                let first = samples[source]
                let next = source + 1 < samples.count ? samples[source + 1] : 0
                let fraction = Float(cursor - Double(source))
                output[i] += voice.gain * (first + fraction * (next - first))
                cursor += voice.rate
            }
            voices[index].cursor = cursor
        }
        voices.removeAll { $0.cursor >= Double($0.clip.samples.count) }
        for i in output.indices {
            let sum = output[i]
            output[i] = [max(-1, min(1, sum.x)), max(-1, min(1, sum.y))]
        }
        return output
    }

    /// Opt-in route uses the same admitted clips and cursors. Per-frame
    /// envelopes are independent of block subdivision and voice end offsets.
    /// Work is bounded by maximumVoices * frames, with no per-voice buffers.
    private mutating func renderRouted(frames: Int, policy: inout AudioMixPolicy) -> [SIMD2<Float>] {
        var output = [SIMD2<Float>](repeating: .zero, count: frames)
        let ceiling = Float(policy.profile.sampleHeadroom)
        let cap = Double(ceiling) > policy.profile.sampleHeadroom ? ceiling.nextDown : ceiling
        for frame in output.indices {
            var dialogue = false
            var important = false
            for voice in voices where voice.cursor < Double(voice.clip.samples.count) {
                guard policy.levels[voice.bus] > 0, voice.gain.x > 0 || voice.gain.y > 0 else { continue }
                dialogue = dialogue || voice.bus == .dialogue
                important = important || voice.important
            }
            policy.advance(dialogueActive: dialogue, importantActive: important)

            var protectedSum = SIMD2<Double>.zero
            var backgroundSum = SIMD2<Double>.zero
            var protectedPeak = SIMD2<Double>.zero
            var backgroundPeak = SIMD2<Double>.zero
            for index in voices.indices {
                let voice = voices[index]
                let samples = voice.clip.samples
                let source = Int(voice.cursor)
                guard source < samples.count else { continue }
                let fraction = voice.cursor - Double(source)
                let first = Double(samples[source])
                let next = source + 1 < samples.count ? Double(samples[source + 1]) : 0
                let amplitude = first + fraction * (next - first)
                // Mutes and ducking never alter the independent playback clock.
                voices[index].cursor += voice.rate
                let gain = SIMD2<Double>(voice.gain) * policy.voiceGain(bus: voice.bus, important: voice.important)
                if voice.bus == .dialogue || voice.important {
                    protectedSum += gain * amplitude
                    protectedPeak += gain
                } else {
                    backgroundSum += gain * amplitude
                    backgroundPeak += gain
                }
            }
            let scales = policy.peakScales(protectedPeak: max(protectedPeak.x, protectedPeak.y),
                                           backgroundPeak: max(backgroundPeak.x, backgroundPeak.y))
            let mixed = protectedSum * scales.0 + backgroundSum * scales.1
            // Rounding guard; the gain allocation has already bounded the
            // samples. Round the ceiling downward in the destination type.
            // This is not an intersample limiter.
            output[frame] = SIMD2(max(-cap, min(cap, Float(mixed.x))), max(-cap, min(cap, Float(mixed.y))))
        }
        voices.removeAll { $0.cursor >= Double($0.clip.samples.count) }
        return output
    }

    public mutating func stopAll() {
        voices.removeAll(keepingCapacity: true)
        if let policy = mixPolicy {
            mixPolicy = AudioMixPolicy(profile: policy.profile, levels: policy.levels)
        }
    }
}
