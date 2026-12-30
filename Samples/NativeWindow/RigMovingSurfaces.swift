import AegisCore
import AegisMetal
import simd

/// Six thin strand strips and two overlapping panels on RigStudy's moving
/// head and chest. The solver works in the respective carrier's bind axes.
/// Only the display skeleton has the extra point transforms. Do not feed
/// them into clip playback, mass, body fitting, or gameplay events.
struct RigMovingSurfaces {
    typealias V = SIMD3<Float>
    typealias S = SecondarySurface
    static let strands = 6, nodes = 6, columns = 11, rows = 4
    static let hair = strands * nodes, sheet = columns * rows
    static let count = hair + 2*sheet
    static let bodyCount = RigSecondary.Joint.flap.rawValue + 1
    static let renderCount = bodyCount + count - strands - 2*columns

    let skin: SkinBinding
    let first: Int
    let rest: [V]
    private let proxies: [S.Sphere]
    private var solver: S
    private(set) var pose: Skeleton.Pose
    private(set) var report: S.Report?
    var points: [V] { solver.posedPositions }

    // Each particle drives one row of a two-vertex strip, or one sheet vertex.
    static func vertex(_ i: Int) -> Int { i + min(i,hair) }
    static func pinned(_ i: Int) -> Bool {
        i < hair ? i % nodes == nodes-1 : (i-hair) % sheet >= sheet-columns
    }

    init(figure: SkinBinding, initial: Skeleton.Pose) throws {
        let base = figure.skeleton
        let start = figure.mesh.vertices.count - Self.vertex(Self.count)
        guard base.joints.count == Self.bodyCount, base.id == initial.skeletonID, start >= 0,
              let config = S.Configuration(substeps: 4, fullIterations: 8, reducedIterations: 6,
                  damping: 0.84, maximumSpeed: 0.35, maximumLocalMetres: 3,
                  stretchToleranceMetres: 0.0007, penetrationToleranceMetres: 0.0001)
        else { throw RenderError.resources }
        first = start
        var particles = [S.Particle](), edges = [S.Edge](), pairs = [S.Separation]()
        var joints = base.joints, influences = figure.influences
        let positions = (0..<Self.count).map { figure.mesh.vertices[start + Self.vertex($0)].position }
        rest = positions
        for i in positions.indices {
            let strand = i < Self.hair
            let parent = (strand ? RigMotion.Bone.head : .chest).rawValue
            let pin = Self.pinned(i)
            let index = start + Self.vertex(i)
            particles.append(.init(vertex: index, pinned: pin))
            let joint = pin ? parent : joints.count
            if !pin {
                let anchor = base.inverseBindMatrices[parent] * SIMD4(positions[i],1)
                guard let local = Skeleton.Transform(translation: V(anchor.x,anchor.y,anchor.z))
                else { throw RenderError.resources }
                joints.append(.init(id: UInt32(joint), parentIndex: parent, restLocal: local))
                edges.append(.init(i,i + (strand ? 1 : Self.columns)))
            }
            guard let single = SkinBinding.Influences(jointIndices: [UInt16(joint),0,0,0], weights: [1,0,0,0])
            else { throw RenderError.resources }
            for v in index..<(start + Self.vertex(i+1)) {
                guard Int(influences[v].jointIndices.x) == parent else { throw RenderError.resources }
                influences[v] = single
            }
            if strand {
                if !pin && i >= Self.nodes { pairs.append(.init(i-Self.nodes,i,minimumMetres: 0.004)) }
            } else {
                let column = (i-Self.hair) % Self.columns
                if column > 0 { edges.append(.init(i-1,i)) }
                if !pin && column >= 2 { pairs.append(.init(i-2,i,minimumMetres: 0.0218)) }
                if !pin && i >= Self.hair+Self.sheet {
                    // Allow the lower edge of the lining to extend beyond the cover.
                    let hem = Double(positions[i].y - positions[i-Self.sheet].y)
                    pairs.append(.init(i-Self.sheet,i,minimumMetres: hypot(hem,0.0045)))
                }
            }
        }
        solver = try S(binding: figure, particles: particles, edges: edges, configuration: config, separations: pairs)
        guard joints.count == Self.renderCount,
              let rig = Skeleton(id: 81000 + base.id, joints: joints, maximumJoints: Self.renderCount),
              let binding = SkinBinding(skeleton: rig, mesh: figure.mesh, influences: influences),
              let startPose = rig.pose(localTransforms: initial.locals + joints.dropFirst(Self.bodyCount).map(\.restLocal))
        else { throw RenderError.resources }
        skin = binding
        pose = startPose
        let lift = base.joints[RigMotion.Bone.hips.rawValue].restLocal.translation.y - 0.9
        guard let scalp = S.Sphere(center: [0,1.653+lift,-0.005], radiusMetres: 0.107)
        else { throw RenderError.resources }
        var spheres = [scalp]
        for row in 0..<(Self.rows-1) {
            for column in [1,5,9] {
                let p = positions[Self.hair + row*Self.columns + column]
                guard let torso = S.Sphere(center: [p.x,p.y,0.042], radiusMetres: 0.1)
                else { throw RenderError.resources }
                spheres.append(torso)
            }
        }
        proxies = spheres
    }

    private static func axis(_ points: [V], _ i: Int) -> V {
        if i < hair { return simd_normalize(points[i+1]-points[i]) }
        let column = (i-hair) % columns
        let across = points[i+(column == columns-1 ? 0 : 1)] - points[i-(column == 0 ? 0 : 1)]
        let below = (i-hair) % sheet < columns ? i : i-columns
        return simd_normalize(simd_cross(across, points[i+columns]-points[below]))
    }

    /// Update on the same staged copy as the body. Fractional display samples
    /// are discarded, so they cannot add velocity to the next accepted tick.
    mutating func advance(body: Skeleton.Pose, seconds: Double, reduced: Bool,
                          extraProxy: S.Sphere? = nil) throws {
        let hairDrive = body.locals[RigSecondary.Joint.fringe.rawValue].translation
        let flapDrive = body.locals[RigSecondary.Joint.flap.rawValue].translation
        let before = points
        let loads = rest.indices.map { i -> V in
            let target: V
            if i < Self.hair {
                let lock = i / Self.nodes
                let tip = 1 - Float(i % Self.nodes)/Float(Self.nodes-1)
                let side: Float = lock.isMultiple(of: 2) ? 1 : -1
                let drag = 0.64 + 0.11*Float(lock)
                target = (hairDrive*drag + V(side*0.32*hairDrive.z,0,0))*tip
            } else {
                let outer = i >= Self.hair+Self.sheet
                let slot = (i-Self.hair) % Self.sheet
                let hem = 1 - Float(slot/Self.columns)/Float(Self.rows-1)
                // The center fastening couples both sheets. The corners
                // can billow independently and bend around the fastening.
                let u = Float(slot % Self.columns)/Float(Self.columns-1)
                let crease = sin(6*Float.pi*u + 2*(1-hem))
                let exposed = RigMotion.ease(abs(u-0.5)*3)
                let lift: Float = 0.3 + 0.08*crease + (outer ? exposed*(1+0.24*crease) : 0)
                target = flapDrive * (hem*hem*lift)
            }
            return (target - (before[i]-rest[i])) * 680
        }
        // Pins are rigid in the parent frame. The final fitted head/chest
        // apply once, through the render palette, including on solver fallback.
        if seconds >= 0.000001 {
            report = try solver.advance(pose: solver.binding.skeleton.restPose, seconds: seconds,
                accelerations: loads, proxies: extraProxy.map { proxies + [$0] } ?? proxies,
                detail: reduced ? .reduced : .full)
        }
        let p = points
        var locals = body.locals
        let rig = skin.skeleton
        for i in p.indices where !Self.pinned(i) {
            let anchor = rig.joints[locals.count].restLocal
            // Restore authored transforms exactly. Reconstructing an identity
            // rotation from coincident Float directions need not be bit exact.
            if report?.outcome == .skinnedFallback {
                locals.append(anchor)
                continue
            }
            let pivot = anchor.translation
            let rotation = simd_quatf(from: Self.axis(rest,i), to: Self.axis(p,i))
            guard let local = Skeleton.Transform(translation: pivot + (p[i]-rest[i]), rotationXYZW: rotation.vector)
            else { throw RenderError.resources }
            locals.append(local)
        }
        guard let fitted = rig.pose(localTransforms: locals) else { throw RenderError.resources }
        pose = fitted
    }
}
