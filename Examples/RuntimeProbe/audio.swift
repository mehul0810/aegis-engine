import AegisCore

/// Client-owned, nonverbal gate latch and background. One 60 Hz tick at 48 kHz.
struct GateAudio {
    private enum Fault: Error { case admission, cursor, sample(Int), silence, duplicate }
    private var mixer: AudioCueMixer
    private let latch: AudioCueMixer.Clip
    private let tone: [Float]
    private let background: [Float]

    init() throws {
        mixer = try AudioCueMixer(maximumVoices: 2)
        // Triangle waves with a short decay and exactly representable gains.
        tone = (0..<800).map { i in
            Float(abs(i % 48 - 24) - 12) / 32 * Float(800 - i) / 1024
        }
        background = (0..<800).map { Float(abs($0 % 160 - 80) - 40) / 512 }
        latch = try AudioCueMixer.Clip(monoSamples: tone, sampleRate: 48_000)
        let bed = try AudioCueMixer.Clip(monoSamples: background, sampleRate: 48_000)
        guard try mixer.play(bed, gain: [1, 1], priority: 2) == .started,
              try mixer.play(bed, gain: [0.5, 0.5], priority: 1) == .started
        else { throw Fault.admission }
    }

    mutating func present(action: UInt16?) throws {
        guard action == 7 else { return }
        guard try mixer.play(latch, gain: [1, 0.5], priority: 3) == .replaced
        else { throw Fault.admission }
    }

    mutating func checkMix() throws -> [SIMD2<Float>] {
        let first = try mixer.render(frames: 320)
        guard mixer.activeVoices == 2, mixer.logicalSampleBytes == 6400,
              try mixer.play(latch, gain: [1, 1], priority: 1) == .refused
        else { throw Fault.admission }
        do { _ = try mixer.render(frames: 1025); throw Fault.cursor }
        catch AudioCueMixer.Failure.blockLength {}
        let samples = try first + mixer.render(frames: 480)
        var peak: Float = 0
        for (i, sample) in samples.enumerated() {
            guard sample.x == background[i] + tone[i], sample.y == background[i] + tone[i] / 2
            else { throw Fault.sample(i) }
            peak = max(peak, abs(sample.x - sample.y))
        }
        guard samples.count == 800, peak > 0.1, mixer.activeVoices == 0, mixer.logicalSampleBytes == 0
        else { throw Fault.silence }
        return samples
    }

    mutating func checkDuplicate() throws {
        guard mixer.activeVoices == 0,
              try mixer.render(frames: 800).allSatisfy({ $0 == .zero }) else { throw Fault.duplicate }
    }
}
