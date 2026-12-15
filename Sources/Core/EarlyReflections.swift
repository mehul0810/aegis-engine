/// A stereo feed-forward room response. A single owner supplies one ordered
/// stream at the configured rate. Delays are in seconds, never frame counts.
public struct EarlyReflections: Sendable {
    private var history: [SIMD2<Float>]
    private let short: Int
    private var cursor = 0
    private var previous: Float = 0

    public init?(sampleRate: Int, firstSeconds: Float, secondSeconds: Float) {
        guard (8_000...192_000).contains(sampleRate), (0.001...0.1).contains(firstSeconds),
              (firstSeconds...0.1).contains(secondSeconds) else { return nil }
        short = Int((firstSeconds * Float(sampleRate)).rounded())
        let long = Int((secondSeconds * Float(sampleRate)).rounded())
        guard short < long else { return nil }
        history = Array(repeating: .zero, count: long)
    }

    public mutating func reset() {
        for i in history.indices { history[i] = .zero }
        cursor = 0
        previous = 0
    }

    /// Returns a dry/wet blend. Invalid input leaves the delay line untouched.
    public mutating func render(_ input: [SIMD2<Float>], enclosure: Float) -> [SIMD2<Float>]? {
        guard (1...4096).contains(input.count), (0...1).contains(enclosure),
              input.allSatisfy({ (-1...1).contains($0.x) && (-1...1).contains($0.y) }) else { return nil }
        var output = [SIMD2<Float>]()
        output.reserveCapacity(input.count)
        for (i, sample) in input.enumerated() {
            let mix = previous + (enclosure - previous) * Float(i + 1) / Float(input.count)
            let near = history[(cursor + history.count - short) % history.count]
            let far = history[cursor]
            history[cursor] = sample
            cursor = (cursor + 1) % history.count
            let echo = SIMD2(near.y, near.x) * 0.21 + far * 0.12
            output.append(sample * (1 - 0.33 * mix) + echo * mix)
        }
        previous = enclosure
        return output
    }
}
