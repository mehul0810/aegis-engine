/// Two independently sampled control tracks. The consumer maps normalized
/// values to its rig, chooses a tick rate and supplies the playback clock.
/// A missing track is neutral. Anchor both ends to return to neutral.
public struct FacialPerformance: Sendable {
    public struct Expression: Equatable, Sendable {
        public let tick: UInt32
        public let gaze: SIMD2<Float>
        public let blink: Float
        public let smile: Float
        public let brow: Float

        public init(tick: UInt32, gaze: SIMD2<Float> = .zero, blink: Float = 0,
                    smile: Float = 0, brow: Float = 0) {
            self.tick = tick
            self.gaze = gaze
            self.blink = blink
            self.smile = smile
            self.brow = brow
        }
    }

    /// A caller-authored visual speech target. No phoneme recognition or audio ownership.
    public struct Viseme: Equatable, Sendable {
        public let tick: UInt32
        public let jaw: Float
        public let round: Float
        public init(tick: UInt32, jaw: Float = 0, round: Float = 0) {
            self.tick = tick
            self.jaw = jaw
            self.round = round
        }
    }

    public struct Sample: Equatable, Sendable {
        public let gaze: SIMD2<Float>
        public let blink, smile, brow, jaw, round: Float
    }

    private let expressions: [Expression]
    private let visemes: [Viseme]
    public let keyCount: Int

    public init?(expressions: [Expression], visemes: [Viseme], maximumKeys: Int) {
        guard (1...4096).contains(maximumKeys), expressions.count <= maximumKeys,
              visemes.count <= maximumKeys - expressions.count,
              !expressions.isEmpty || !visemes.isEmpty else { return nil }
        for (i, key) in expressions.enumerated() {
            guard i == 0 || key.tick > expressions[i-1].tick,
                  (-1...1).contains(key.gaze.x), (-1...1).contains(key.gaze.y),
                  (-1...1).contains(key.brow), (0...1).contains(key.blink), (0...1).contains(key.smile)
            else { return nil }
        }
        for (i, key) in visemes.enumerated() {
            guard i == 0 || key.tick > visemes[i-1].tick,
                  (0...1).contains(key.jaw), (0...1).contains(key.round) else { return nil }
        }
        self.expressions = expressions
        self.visemes = visemes
        keyCount = expressions.count + visemes.count
    }

    /// Sample using an absolute PCM frame within this take. Supply the playback
    /// cursor after pause/seek correction, never a buffered write position.
    /// Fade articulation toward zero for distant views without retiming expression.
    public func sample(audioFrame: UInt64, sampleRate: Int, ticksPerSecond: Int,
                       articulation: Float = 1) -> Sample? {
        guard (8_000...192_000).contains(sampleRate), (1...240).contains(ticksPerSecond),
              audioFrame <= UInt64(sampleRate) * 86_400, (0...1).contains(articulation),
              let pose = sample(at: Double(audioFrame) * Double(ticksPerSecond) / Double(sampleRate))
        else { return nil }
        return Sample(gaze: pose.gaze, blink: pose.blink, smile: pose.smile, brow: pose.brow,
                      jaw: pose.jaw * articulation, round: pose.round * articulation)
    }

    /// Random access with endpoint holds and zero velocity at authored keys.
    public func sample(at tick: Double) -> Sample? {
        guard tick.isFinite, tick >= 0 else { return nil }
        func interval<T>(_ keys: [T], _ neutral: T, _ time: (T) -> UInt32) -> (T,T,Float) {
            guard let first = keys.first, let last = keys.last else { return (neutral,neutral,0) }
            if tick <= Double(time(first)) { return (first,first,0) }
            if tick >= Double(time(last)) { return (last,last,0) }
            var left = 0, right = keys.count - 1
            while right - left > 1 {
                let mid = left + (right-left)/2
                if Double(time(keys[mid])) <= tick { left = mid } else { right = mid }
            }
            let low = time(keys[left]), high = time(keys[right])
            let u = (tick-Double(low)) / Double(high-low)
            return (keys[left], keys[right], Float(u*u*(3-2*u)))
        }
        let (a,b,t) = interval(expressions, Expression(tick: 0)) { $0.tick }
        let (c,d,u) = interval(visemes, Viseme(tick: 0)) { $0.tick }
        func blend(_ x: Float, _ y: Float, _ amount: Float) -> Float {
            Float(Double(x) + (Double(y)-Double(x)) * Double(amount))
        }
        return Sample(gaze: [blend(a.gaze.x,b.gaze.x,t), blend(a.gaze.y,b.gaze.y,t)],
                      blink: blend(a.blink,b.blink,t), smile: blend(a.smile,b.smile,t),
                      brow: blend(a.brow,b.brow,t), jaw: blend(c.jaw,d.jaw,u), round: blend(c.round,d.round,u))
    }
}

/// A game supplies neutral positions and displacement vectors in metres.
/// One vertex can participate in several additive shapes.
public struct FacialShapeVertex: Sendable {
    private let rest, jaw, round, smile, blink, brow: SIMD3<Float>

    public init?(rest: SIMD3<Float>, jaw: SIMD3<Float> = .zero, round: SIMD3<Float> = .zero,
                 smile: SIMD3<Float> = .zero, blink: SIMD3<Float> = .zero, brow: SIMD3<Float> = .zero) {
        func fits(_ v: SIMD3<Float>, _ limit: Float) -> Bool {
            abs(v.x) <= limit && abs(v.y) <= limit && abs(v.z) <= limit
        }
        guard fits(rest, 2), fits(jaw, 0.1), fits(round, 0.1), fits(smile, 0.1),
              fits(blink, 0.1), fits(brow, 0.1) else { return nil }
        self.rest = rest
        self.jaw = jaw
        self.round = round
        self.smile = smile
        self.blink = blink
        self.brow = brow
    }

    public func position(_ pose: FacialPerformance.Sample) -> SIMD3<Float> {
        let mouth = jaw * pose.jaw + round * pose.round + smile * pose.smile
        return rest + mouth + blink * pose.blink + brow * pose.brow
    }
}
