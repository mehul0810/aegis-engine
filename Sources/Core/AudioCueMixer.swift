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
        var cursor: Double = 0
    }

    private let maximumVoices: Int
    private var voices: [Voice] = []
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

    /// Linear left/right gains. At capacity a strictly higher priority cue
    /// replaces the oldest voice among those at the lowest priority.
    public mutating func play(_ clip: Clip, gain: SIMD2<Float>, priority: UInt8) throws -> Admission {
        guard gain.x.isFinite, gain.y.isFinite, (0...1).contains(gain.x), (0...1).contains(gain.y)
        else { throw Failure.invalidGain }
        return admit(clip, gain: gain, rate: 1, priority: priority)
    }

    /// Fixed for the lifetime of this one-shot. Supply band-limited source
    /// material appropriate to the requested rate when pitching up.
    public mutating func play(_ clip: Clip, spatial cue: SpatialAudioCue, priority: UInt8) -> Admission {
        admit(clip, gain: cue.gain, rate: Double(cue.playbackRate), priority: priority)
    }

    private mutating func admit(_ clip: Clip, gain: SIMD2<Float>, rate: Double, priority: UInt8) -> Admission {
        let full = voices.count == maximumVoices
        if full {
            guard let victim = voices.indices.min(by: { voices[$0].priority < voices[$1].priority }),
                  voices[victim].priority < priority else { return .refused }
            voices.remove(at: victim)
        }
        voices.append(Voice(clip: clip, gain: gain, priority: priority, rate: rate))
        return full ? .replaced : .started
    }

    /// Sum in admission order, clamp the final channels to ±1 and release
    /// completed voices. Invalid pulls leave every cursor intact.
    public mutating func render(frames: Int) throws -> [SIMD2<Float>] {
        guard (1...1024).contains(frames) else { throw Failure.blockLength }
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

    public mutating func stopAll() {
        voices.removeAll(keepingCapacity: true)
    }
}
