import AegisCore
import simd

/// Original driver-side blocking in metres in the yard coupe's chassis frame.
/// One track runs in either direction. Physics owns the eventual handoff.
struct CoupeBoarding {
    typealias Point = SIMD3<Float>
    static let approach = 48
    static let bend = 96
    static let reach = approach + bend
    static let ticks = reach + CoupeDriver.releaseTicks
    static let stance = Point(-1.23, 0, -0.14)
    static let trailingAnkle = stance + Point(0,CoupeDriver.soleDepth,-0.094)
    static let lastPlant = 65
    static let sampleStride = 5

    struct Frame {
        let sample: Int
        let weight: Float
        let root: Point
        let yaw: Float

        func mix(_ a: Point, _ b: Point) -> Point { a + (b-a)*weight }

        func ankle(_ poses: [CoupeBoarding], leg: Int) -> Point {
            mix(poses[sample].legs[leg].ankle, poses[min(sample+1,poses.count-1)].legs[leg].ankle)
        }
    }

    /// Apply the same linear blend as the vertex stage before correcting
    /// the small chord error from rotating around a planted foot.
    static func track() -> (poses: [CoupeBoarding], frames: [Frame])? {
        let poses = stride(from: 0, through: bend, by: sampleStride).compactMap { CoupeBoarding(tick: $0) }
        guard poses.count == bend/sampleStride + 1 else { return nil }
        var frames = [Frame]()
        for tick in 0...bend {
            guard let pose = CoupeBoarding(tick: tick) else { return nil }
            let sample = tick/sampleStride
            var weight = sample+1 < poses.count ? Float(tick%sampleStride)/Float(sampleStride) : 0
            // Ease away from the fixed contact, reaching full speed at
            // the next key. Keep the pelvis on the pan during lift-off.
            if sample*sampleStride == lastPlant {
                weight = weight*weight*(2-weight)
            }
            let frame = Frame(sample: sample, weight: weight, root: pose.root, yaw: pose.yaw)
            if tick < lastPlant + sampleStride {
                let rotation = simd_quatf(angle: pose.yaw, axis: [0,1,0])
                var root = trailingAnkle - rotation.act(frame.ankle(poses,leg: 1))
                if tick > lastPlant {
                    root += (pose.root-root)*ease(tick-lastPlant,sampleStride)
                    root.y = pose.root.y
                }
                frames.append(Frame(sample: sample, weight: weight, root: root, yaw: pose.yaw))
            } else {
                frames.append(frame)
            }
        }
        return (poses,frames)
    }

    // Uniformly spaced hip offsets, then yaw and forward lean in radians.
    private static let offsets: [Point] = [
        stance, [-1.17,-0.087,-0.14], [-1.07,-0.245,-0.14],
        [-0.93,-0.375,-0.14], [-0.735,-0.409,-0.15],
        [-0.56,-0.409,-0.17], [-0.435,-0.409,-0.19],
        [-0.37,-0.409,-0.21], CoupeDriver.origin
    ]
    private static let angles: [Point] = [
        [.pi/2,0,0], [.pi/2,-0.27,0], [.pi/2,-0.51,0],
        [.pi/2,-0.68,0], [1.65,-0.77,0], [2.03,-0.78,0],
        [2.65,-0.57,0], [3.05,-0.26,0], [.pi,0,0]
    ]

    let tick: Int
    let root: Point
    let yaw: Float
    let lean: simd_quatf
    let hands: Float
    static let hip = Point(0,0.924,0)
    struct Leg {
        let knee, ankle: Point
    }
    let legs: [Leg]

    static func ease(_ elapsed: Int, _ duration: Int) -> Float {
        let t = Float(max(0,min(duration,elapsed))) / Float(duration)
        return t*t*(3-2*t)
    }

    init?(tick: Int) {
        guard (0...Self.bend).contains(tick) else { return nil }
        func sample(_ keys: [Point]) -> Point? {
            let i = min(tick / 12, keys.count-2)
            return MonotoneCubic.sample(previous: keys[max(0,i-1)], start: keys[i], end: keys[i+1],
                next: keys[min(i+2,keys.count-1)], progress: Float(tick-i*12)/12)
        }
        guard let root = sample(Self.offsets), let angle = sample(Self.angles) else { return nil }
        self.tick = tick
        self.root = root
        yaw = angle.x
        lean = simd_quatf(angle: angle.y, axis: [1,0,0])
        hands = Self.ease(tick-12, 78)
        var pair = [Leg]()
        for side: Float in [-1,1] {
            // Keep each foot planted during the descent, bring the leading
            // foot over the sill first, then fold into the authored footwell.
            let lift = Self.ease(tick - (side < 0 ? 29 : Self.lastPlant), 21)
            let draw = Self.ease(tick - (side < 0 ? 34 : Self.lastPlant), side < 0 ? 34 : 30)
            let hip = Point(side*0.087,0.924,0.009)
            let planted = simd_quatf(angle: -angle.x, axis: [0,1,0]).act(
                Self.stance + Point(0,CoupeDriver.soleDepth,-side*0.094) - root)
            let seated = Point(side*0.102,0.753,-0.48)
            var ankle = planted + (seated-planted)*draw
            ankle.y = planted.y + (seated.y-planted.y)*lift + 0.13*lift*(1-draw)
            guard let chain = TwoBoneReach.solve(root: hip, joint: hip+[0,-0.42,0],
                tip: hip+[0,-0.84,0], target: ankle, bendDirection: [side*0.12,0,-1]) else { return nil }
            let folded = side < 0 ? Self.ease(tick-42, 37) : Self.ease(tick-Self.lastPlant, 30)
            let knee = chain.joint + (Point(side*0.114,0.951,-0.335)-chain.joint)*folded
            pair.append(Leg(knee: knee, ankle: chain.tip + (seated-chain.tip)*folded))
        }
        legs = pair
    }
}
