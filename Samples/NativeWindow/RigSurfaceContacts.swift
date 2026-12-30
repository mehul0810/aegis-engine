import AegisCore
import AegisMetal
import simd

/// The head and jacket particles share one table but use different bind
/// frames. Express each arm in both frames and limit it to the matching rows.
struct RigSurfaceContacts {
    typealias Layout = RigMovingSurfaces
    typealias Bone = RigMotion.Bone
    typealias V = SIMD3<Float>
    typealias Capsule = SecondarySurface.Capsule

    static let torso = 1..<Layout.rows
    static let limbs = Layout.rows..<(Layout.rows + 12)
    let capsules: [Capsule]

    init(rig: Skeleton, body: Skeleton.Pose, previous: Self? = nil) throws {
        guard let globals = rig.globalMatrices(for: body) else { throw RenderError.resources }
        let lift = rig.joints[Bone.hips.rawValue].restLocal.translation.y - 0.9
        let hair = 0..<Layout.hair
        let panels = Layout.hair..<Layout.count
        var result = [Capsule]()
        func add(_ a: V, _ b: V, _ radius: Float, _ range: Range<Int>) throws {
            let old = previous?.capsules[result.count]
            guard let cap = Capsule(start: a, end: b, previous: old.map { ($0.start,$0.end) },
                                    radiusMetres: radius, particles: range) else { throw RenderError.resources }
            result.append(cap)
        }

        // Rounded forehead and three transverse jacket bands. The latter
        // include 4 mm of fabric beyond the 140 mm jacket front.
        let brow = V(0,1.66+lift,0.042)
        try add(brow,brow,0.0705,hair)
        for row in 0..<(Layout.rows-1) {
            let y = 1.227 + lift + 0.119 * Float(row)/Float(Layout.rows-1)
            try add([-0.055,y,0.044],[0.055,y,0.044],0.1,panels)
        }

        for (carrier, range) in [(Bone.head,hair),(.chest,panels)] {
            let index = carrier.rawValue
            let toBind = (globals[index] * rig.inverseBindMatrices[index]).inverse
            func point(_ bone: Bone, _ local: V = .zero) -> V {
                let p = toBind * (globals[bone.rawValue] * SIMD4<Float>(local,1))
                return V(p.x,p.y,p.z)
            }
            for right in [false,true] {
                let hand: Bone = right ? .rightHand : .leftHand
                let shoulder = point(right ? .rightShoulder : .leftShoulder)
                let elbow = point(right ? .rightElbow : .leftElbow)
                let wrist = point(hand)
                try add(shoulder,elbow,0.078,range)
                try add(elbow,wrist,0.059,range)
                try add(wrist,point(hand,RigMotion.palmOffset),0.031,range)
            }
        }
        guard result.count == Self.limbs.upperBound else { throw RenderError.resources }
        capsules = result
    }
}
