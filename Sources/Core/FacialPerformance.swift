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

    /// Normalized articulators beyond jaw and rounding. Tuck draws the
    /// lower lip back under the upper incisors. Press closes both lips.
    /// Values are validated together with their owning key.
    public struct LipShape: Equatable, Sendable {
        public let press, tuck, spread, tongue: Float

        public init(press: Float = 0, tuck: Float = 0, spread: Float = 0, tongue: Float = 0) {
            self.press = press
            self.tuck = tuck
            self.spread = spread
            self.tongue = tongue
        }

        fileprivate var valid: Bool {
            (0...1).contains(press) && (0...1).contains(tuck)
                && (0...1).contains(spread) && (0...1).contains(tongue)
        }

        fileprivate func scaled(by weight: Float) -> Self {
            Self(press: press*weight, tuck: tuck*weight, spread: spread*weight, tongue: tongue*weight)
        }
    }

    /// A caller-authored visual speech target. No phoneme recognition or audio ownership.
    public struct Viseme: Equatable, Sendable {
        public let tick: UInt32
        public let jaw: Float
        public let round: Float
        public let lips: LipShape?

        public init(tick: UInt32, jaw: Float = 0, round: Float = 0) {
            self.init(tick: tick, jaw: jaw, round: round, lips: nil)
        }

        public init(tick: UInt32, jaw: Float, round: Float, lips: LipShape?) {
            self.tick = tick
            self.jaw = jaw
            self.round = round
            self.lips = lips
        }
    }

    /// Preserve unkeyed contributions until the receiving rig supplies
    /// its own two-channel fallback. Pressure and tongue use different
    /// phases when the tongue anticipates the next sound.
    struct LipBlend: Equatable, Sendable {
        let shape: LipShape
        let rawPressure, rawTongue: Float
        let closure: Float

        func resolvingPressure(_ fallback: Float) -> Self {
            let press = rawPressure * fallback
            let resolved = LipShape(press: min(1,shape.press + press), tuck: shape.tuck,
                                    spread: shape.spread, tongue: shape.tongue)
            return Self(shape: resolved, rawPressure: 0, rawTongue: rawTongue,
                        closure: min(1,closure + press))
        }

        func scaled(by weight: Float) -> Self {
            // Scale the visible squeeze, but preserve the constraint on
            // jaw travel. Scaling both jaw and closure reopens a seal.
            Self(shape: shape.scaled(by: weight), rawPressure: rawPressure, rawTongue: rawTongue,
                 closure: weight == 0 ? 0 : closure)
        }
    }

    public struct Sample: Equatable, Sendable {
        public let gaze: SIMD2<Float>
        public let blink, smile, brow, jaw, round: Float
        let blend: LipBlend?
        /// Authored contributions only. A raw jaw/round key leaves the
        /// complementary amount to the receiving rig.
        public var lips: LipShape? { blend?.shape }

        init(gaze: SIMD2<Float>, blink: Float, smile: Float, brow: Float,
             jaw: Float, round: Float, blend: LipBlend? = nil) {
            self.gaze = gaze
            self.blink = blink
            self.smile = smile
            self.brow = brow
            self.jaw = jaw
            self.round = round
            self.blend = blend
        }

        func tongueLift(fallback: Float) -> Float {
            guard let blend else { return fallback }
            return min(1, blend.shape.tongue + fallback*blend.rawTongue)
        }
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
                  (0...1).contains(key.jaw), (0...1).contains(key.round),
                  key.lips?.valid != false else { return nil }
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
        sample(audioFrame: audioFrame, sampleRate: sampleRate, ticksPerSecond: ticksPerSecond,
               anticipationFrames: 0, articulation: articulation)
    }

    /// Lead the rounding, spread, tongue and lower-lip transition by up
    /// to 80 ms within a viseme interval. The lead fades to zero at both
    /// keys. Jaw, bilabial contact and expression keep their exact timing.
    public func sample(audioFrame: UInt64, sampleRate: Int, ticksPerSecond: Int,
                       anticipationFrames: Int, articulation: Float = 1) -> Sample? {
        guard (8_000...192_000).contains(sampleRate), (1...240).contains(ticksPerSecond),
              audioFrame <= UInt64(sampleRate) * 86_400, (0...1).contains(articulation),
              (0...(sampleRate * 80 / 1000)).contains(anticipationFrames)
        else { return nil }
        let tick = Double(audioFrame) * Double(ticksPerSecond) / Double(sampleRate)
        let lead = Double(anticipationFrames) * Double(ticksPerSecond) / Double(sampleRate)
        let pose = sample(at: tick, lead: lead)
        return Sample(gaze: pose.gaze, blink: pose.blink, smile: pose.smile, brow: pose.brow,
                      jaw: pose.jaw * articulation, round: pose.round * articulation,
                      blend: pose.blend?.scaled(by: articulation))
    }

    /// Random access with endpoint holds and zero velocity at authored keys.
    public func sample(at tick: Double) -> Sample? {
        guard tick.isFinite, tick >= 0 else { return nil }
        return sample(at: tick, lead: 0)
    }

    private func sample(at tick: Double, lead: Double) -> Sample {
        func interval<T>(_ keys: [T], _ neutral: T, _ time: (T) -> UInt32) -> (T,T,Double) {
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
            return (keys[left], keys[right], u)
        }
        let (a,b,phase) = interval(expressions, Expression(tick: 0)) { $0.tick }
        let (c,d,fraction) = interval(visemes, Viseme(tick: 0)) { $0.tick }
        func ease(_ x: Double) -> Float { Float(x*x*(3-2*x)) }
        let t = ease(phase), u = ease(fraction)
        // With at most a quarter interval of lead, the warped phase
        // stays monotone, including for adjacent one-tick consonants.
        let advance = min(1, 4*lead/Double(max(1,d.tick-c.tick)))
        let early = ease(fraction + advance*fraction*(1-fraction))
        func blend(_ x: Float, _ y: Float, _ amount: Float) -> Float {
            Float(Double(x) + (Double(y)-Double(x)) * Double(amount))
        }
        let mouth: LipBlend?
        if (c.lips == nil && d.lips == nil) || (fraction == 0 && c.lips == nil) {
            mouth = nil
        } else {
            let x = c.lips ?? LipShape(), y = d.lips ?? LipShape()
            let shape = LipShape(press: blend(x.press,y.press,u), tuck: blend(x.tuck,y.tuck,early),
                                 spread: blend(x.spread,y.spread,early), tongue: blend(x.tongue,y.tongue,early))
            let from: Float = c.lips == nil ? 1 : 0, to: Float = d.lips == nil ? 1 : 0
            mouth = LipBlend(shape: shape, rawPressure: blend(from,to,u), rawTongue: blend(from,to,early),
                             closure: shape.press)
        }
        return Sample(gaze: [blend(a.gaze.x,b.gaze.x,t), blend(a.gaze.y,b.gaze.y,t)],
                      blink: blend(a.blink,b.blink,t), smile: blend(a.smile,b.smile,t),
                      brow: blend(a.brow,b.brow,t), jaw: blend(c.jaw,d.jaw,u),
                      round: blend(c.round,d.round,early), blend: mouth)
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
