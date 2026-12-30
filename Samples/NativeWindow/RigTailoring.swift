import AegisCore
import AegisMetal
import simd

/// A sparse deformation cage in the study's bind space. The same cloth
/// topology fits both cuts. Actual body skinning follows the solve, so an
/// elbow bend cannot stretch a distance constraint between two bind frames.
struct RigTailoring {
    typealias V = SIMD3<Float>
    typealias S = SecondarySurface
    enum Region: Int, CaseIterable { case locks, waist, back, left, right }
    static let locks = 8
    static let hairVertices = locks * 16
    // Three free nodes per lock, 24 around the waist, seven around the
    // chest (the pocket center is stitched), 16 on each sleeve.
    static let jointCount = 3*locks + 24 + 7 + 32
    struct Point {
        let region: Region
        let anchor: Int
        let joint: Int?
        let axis: Int
        let normal: V
    }

    let crown: Range<Int>
    let points: [Point]
    let rest: [V]
    let hulls: [S.Capsule]
    private var solver: S
    private(set) var report: S.Report?
    var positions: [V] { solver.posedPositions }

    init(figure: SkinBinding, end: Int, joints: inout [Skeleton.Joint],
         influences: inout [SkinBinding.Influences]) throws {
        let mesh = figure.mesh
        let start = end - Self.hairVertices
        let coats = mesh.submeshes.filter { $0.material.rawValue == 0 }
        guard start >= 0, coats.count == 3,
              let config = S.Configuration(substeps: 4, fullIterations: 8, reducedIterations: 6,
                damping: 0.83, maximumSpeed: 0.34, maximumLocalMetres: 3,
                stretchToleranceMetres: 0.0007, penetrationToleranceMetres: 0.0001)
        else { throw RenderError.resources }
        var sites = [Point](), edges = [S.Edge](), capsules = [S.Capsule]()
        let lift = figure.skeleton.joints[RigMotion.Bone.hips.rawValue].restLocal.translation.y - 0.9

        func add(_ region: Region, _ vertex: Int, axis: Int, free: Bool) throws {
            let parent = Int(influences[vertex].jointIndices.x)
            let v = mesh.vertices[vertex]
            sites.append(.init(region: region, anchor: vertex, joint: free ? joints.count : nil,
                               axis: axis, normal: v.normal))
            if free {
                let p = figure.skeleton.inverseBindMatrices[parent] * SIMD4(v.position,1)
                guard let local = Skeleton.Transform(translation: V(p.x,p.y,p.z)) else { throw RenderError.resources }
                joints.append(.init(id: UInt32(joints.count), parentIndex: parent, restLocal: local))
            }
        }

        func hull(_ a: V, _ b: V, _ radius: Float, from first: Int) throws {
            let dy = V(0,lift,0)
            guard let c = S.Capsule(start: a+dy, end: b+dy, radiusMetres: radius, particles: first..<sites.count)
            else { throw RenderError.resources }
            // A penetrating bind pose creates a spurious impulse at startup
            // and prevents an unloaded garment from settling back to rest.
            let axis = b-a
            for site in sites[first...] where site.joint != nil {
                let p = mesh.vertices[site.anchor].position - dy - a
                let t = min(1,max(0,simd_dot(p,axis)/simd_length_squared(axis)))
                guard simd_length(p-axis*t) >= radius else {
                    throw RenderError.badCommand("Tailored bind overlap at vertex \(site.anchor)")
                }
            }
            capsules.append(c)
        }

        for lock in 0..<Self.locks {
            for row in 0..<4 {
                let vertex = start + lock*8 + 2*row
                let i = sites.count
                try add(.locks, vertex, axis: i+1, free: row < 3)
                if let joint = sites[i].joint {
                    edges.append(.init(i,i+1))
                    guard let skin = SkinBinding.Influences(jointIndices: [UInt16(joint),0,0,0], weights: [1,0,0,0])
                    else { throw RenderError.resources }
                    for v in [vertex,vertex+1,vertex+8*Self.locks,vertex+8*Self.locks+1] { influences[v] = skin }
                }
            }
        }
        try hull([0,1.615,0.01],[0,1.665,0.01],0.078,from: 0)

        // The crown follows the upper portions of the two front guides.
        // Taper to the head at the hairline and the whorl. Blend across
        // the part in bind space so the duplicate UV seam stays closed.
        guard let cap = mesh.submeshes.first(where: { $0.material.rawValue == RigStudy.Surface.hair.rawValue }),
              cap.indexRange.count == 22*5*6 + 66,
              let base = mesh.indices[cap.indexRange].min().map(Int.init), base + 6*23 < start,
              let left = sites[2].joint, let right = sites[6].joint else { throw RenderError.resources }
        crown = (base+23)..<(base+5*23)
        for i in crown {
            let v = mesh.vertices[i]
            let part = RigMotion.ease(0.5 + 7*v.position.x)
            let amount = 0.095 * sin(Float.pi*v.uv.y)
            let head = UInt16(RigMotion.Bone.head.rawValue)
            guard influences[i].jointIndices.x == head,
                  let row = SkinBinding.Influences(jointIndices: [head,UInt16(left),UInt16(right),0],
                      weights: [1-amount,amount*(1-part),amount*part,0]) else { throw RenderError.resources }
            influences[i] = row
        }

        for (part, coat) in coats.enumerated() {
            let torso = part == 0
            let columns = torso ? 8 : 4
            let rows = torso ? 6 : 7
            let first = sites.count
            guard let base = mesh.indices[coat.indexRange].min().map(Int.init),
                  base+17*rows <= start, coat.indexRange.count == (torso ? 7 : 8)*16*6
            else { throw RenderError.resources }
            for row in 0..<rows {
                let band = first + row*columns
                let moving = torso ? (row < 3 || row == 4) : (row == 1 || row == 2 || row == 4 || row == 5)
                let region: Region = torso ? (row < 3 ? .waist : .back) : (part == 1 ? .left : .right)
                for c in 0..<columns {
                    let i = band+c
                    let pinned = torso && row == 4 && c == 2
                    try add(region,base+17*row+c*(16/columns),axis: i+columns,free: moving && !pinned)
                    edges.append(.init(i,band+(c+1)%columns))
                    if row > 0 { edges.append(.init(i-columns,i)) }
                }
                if !moving { continue }
                // Interpolate the primary skin weight around each band.
                // Preserve the elbow blend and give both UV seams identical motion.
                for j in 0...16 {
                    let v = base + row*17 + j
                    let old = influences[v]
                    let c = (j % 16)*columns
                    let t = Float(c % 16)/16
                    let parent = Int(old.jointIndices.x)
                    let left = sites[band+c/16].joint ?? parent
                    let right = sites[band+(c/16+1)%columns].joint ?? parent
                    guard let skin = SkinBinding.Influences(
                        jointIndices: [UInt16(left),UInt16(right),old.jointIndices.y,0],
                        weights: [old.weights.x*(1-t),old.weights.x*t,old.weights.y,0])
                    else { throw RenderError.resources }
                    influences[v] = skin
                }
            }
            if torso {
                try hull([0,0.85,0],[0,1.30,0],0.104,from: first)
            } else {
                let x: Float = part == 1 ? -0.246 : 0.246
                try hull([x,1.025,0],[x,1.33,0],0.052,from: first)
            }
        }
        points = sites
        rest = sites.map { mesh.vertices[$0.anchor].position }
        hulls = capsules
        solver = try S(binding: figure, particles: sites.map { .init(vertex: $0.anchor, pinned: $0.joint == nil) },
                       edges: edges, configuration: config)
    }

    mutating func advance(body: Skeleton.Pose, seconds: Double, reduced: Bool,
                          reset: Bool, blocked: Bool) throws {
        guard seconds >= 0.000001 else { return }
        let p = positions
        let wind = body.locals[RigSecondary.Joint.fringe.rawValue].translation
        let drag = body.locals[RigSecondary.Joint.flap.rawValue].translation
        let loads = points.indices.map { i -> V in
            let site = points[i]
            let delta = p[i]-rest[i]
            let n = site.normal
            switch site.region {
            case .locks:
                let strand = i/4
                let gain = Float(3-i%4)/3
                let flow = wind - n*min(0,simd_dot(n,wind))
                // Vary stiffness, curl and damping along the part. The tips
                // trail the leading edge when the gust reverses.
                let twist = simd_cross(n,V(0,1,0))*wind.z*(strand.isMultiple(of: 2) ? 0.38 : -0.38)
                return ((flow+twist)*gain*1.6 - delta) * (420 + 72*Float(strand%4))
            case .waist, .back:
                let fullness: Float = site.region == .back ? 0.7 : 1.25
                let lift = 0.002*sin(15*rest[i].y + 12*rest[i].x)*min(1,simd_length(drag)*140)
                return ((drag + n*lift)*fullness - delta)*650
            case .left, .right:
                let arm: RigMotion.Bone = site.region == .left ? .leftElbow : .rightElbow
                let bend = abs(body.locals[arm.rawValue].rotationXYZW.x)
                let fold: Float = (i/4).isMultiple(of: 2) ? 1 : -1
                let gather = n*(fold*min(0.002,bend*0.005))
                return (drag*0.62 + gather - delta)*750
            }
        }
        var probes = [S.Sphere]()
        if blocked {
            guard let obstacle = S.Sphere(center: rest[0], radiusMetres: 0.25) else { throw RenderError.resources }
            probes.append(obstacle)
        }
        report = try solver.advance(pose: solver.binding.skeleton.restPose, seconds: seconds,
            accelerations: loads, proxies: probes, capsules: hulls, sampling: .swept,
            detail: reduced ? .reduced : .full, reset: reset)
    }

    func append(to locals: inout [Skeleton.Transform], rig: Skeleton) throws {
        let p = positions
        for (i,site) in points.enumerated() {
            guard let j = site.joint else { continue }
            let bind = rig.joints[j].restLocal
            guard j == locals.count else { throw RenderError.resources }
            guard report?.outcome == .simulated else { locals.append(bind); continue }
            let axis = simd_normalize(rest[site.axis]-rest[i])
            let direction = simd_normalize(p[site.axis]-p[i])
            guard let local = Skeleton.Transform(translation: bind.translation + (p[i]-rest[i]),
                rotationXYZW: simd_quatf(from: axis, to: direction).vector) else { throw RenderError.resources }
            locals.append(local)
        }
    }
}
