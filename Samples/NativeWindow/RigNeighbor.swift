import AegisCore
import AegisMetal
import simd

/// A priority crossing on a flat, unobstructed section of the lab.
/// The passer owns the lane. The observer can take one 24 cm sidestep.
struct RigNeighbor {
    static let radius: Double = 0.28
    static let lane: Float = 0.66
    static let home: Float = -0.43
    private var decision: NPCDecision
    private var look = DampedResponse3()
    private var yielding = false
    private(set) var phase: Float = 0
    private(set) var attention = false
    private(set) var avoided = false
    private(set) var resumed = false

    init() throws {
        guard let decision = NPCDecision(memoryCapacity: 1, memoryTicks: 12, sightRadius: 100, cosHalfFOV: 0.1)
        else { throw RenderError.resources }
        self.decision = decision
    }

    var x: Float { Self.home - 0.24 * RigMotion.ease(phase/64) }
    var glance: Float { look.value.x }

    mutating func step(tick: Int, from passer: Float, to destination: Float, fraction: Double) throws {
        // Both prediction inputs use the start of the accepted interval.
        // Check the actual two paths together after selecting the step.
        let speed = Double(destination-passer)*60/fraction
        let p = SIMD2<Double>(Double(x),Double(Self.lane))
        let visitor = SIMD2<Double>(0,Double(passer))
        func cell(_ position: SIMD2<Double>) -> SIMD2<Int> {
            [Int((position.x*100).rounded()), Int((position.y*100).rounded())]
        }
        let result = try decision.advance(tick: UInt64(tick), observer: cell(p), facing: [0,-1],
            stimuli: [.init(id: 1, cell: cell(visitor), visible: true, hearingRadius: 0, strength: 1)],
            grid: nil, routeExpansionBudget: 0, hasLineOfSight: { _,_ in true }, utility: { memory,_ in memory.strength })
        attention = result.attention?.id == 1
        // Test a stationary preference. A predicted conflict requests the
        // single authored sidestep available within this lane.
        let safety = try NPCLocalAvoidance.choose(position: p, preferred: .zero, radius: Self.radius,
            maxSpeed: 0.45, horizon: 1.5, neighbors: [
                .init(id: 1, position: visitor, velocity: [0,speed], radius: Self.radius)
            ])
        guard safety != .overlapping, result.sightChecks <= 1 else { throw RenderError.resources }
        if attention && safety != .velocity(.zero) { yielding = true; avoided = true }
        if yielding && !attention && passer > Self.lane + 0.75 { yielding = false; resumed = true }
        phase = min(64,max(0,phase + (yielding ? 1 : -1)*Float(fraction)))
        let from = p - visitor
        let change = SIMD2<Double>(Double(x),Double(Self.lane)-Double(destination)) - from
        let squared = simd_length_squared(change)
        let u = squared > 0 ? min(1,max(0,-simd_dot(from,change)/squared)) : 0
        guard simd_length(from + change*u) >= 2 * Self.radius else {
            throw RenderError.badCommand("Overlapping crossing discs")
        }
        let ack: Float = attention && passer < Self.lane ? -0.22 : 0
        guard look.advance(toward: [ack,0,0], angularFrequency: 12, seconds: Float(fraction/60)) else {
            throw RenderError.resources
        }
    }

    /// Choose once at spawn. The native table accepts at most eight meshes,
    /// including the primary skin. Use its existing validated clip and fit.
    struct Poses {
        let entries: [SceneMeshResourceTable.Entry]

        init(eye: SIMD3<Float>) throws {
            let detailed = simd_distance(eye,[home,0.94,lane]) <= 3.85
            let ticks = detailed ? [480,491,502,512,522,533,544] : [480,512,544]
            var source = try RigMotion(curb: false, course: .level, longLegs: false, performance: false,
                                       phonemes: false, secondary: false, fixed: true)
            let binding = try RigFigure.binding(source.rig, study: detailed)
            var result = [SceneMeshResourceTable.Entry]()
            for tick in ticks {
                while source.tick < tick { try source.step() }
                guard let palette = binding.palette(for: source.pose) else { throw RenderError.resources }
                let vertices = try binding.mesh.vertices.enumerated().map { i, v -> SceneMesh.Vertex in
                    let row = binding.influences[i]
                    guard let t = v.tangent else { throw RenderError.resources }
                    var transform = simd_float4x4(diagonal: .zero)
                    for k in 0..<4 where row.weights[k] > 0 {
                        transform += palette[Int(row.jointIndices[k])] * row.weights[k]
                    }
                    let point = transform * SIMD4(v.position,1)
                    func unit(_ v: SIMD3<Float>) -> SIMD3<Float> { v / simd_length(v) }
                    func xyz(_ v: SIMD4<Float>) -> SIMD3<Float> { [v.x,v.y,v.z] }
                    let normal = unit(xyz(transform * SIMD4(v.normal,0)))
                    let along = xyz(transform * SIMD4(t.x,t.y,t.z,0))
                    let tangent = unit(along-normal*simd_dot(along,normal))
                    return .init(position: xyz(point)-SIMD3(0,0,source.travel), normal: normal,
                                 uv: v.uv, tangent: SIMD4(tangent,t.w))
                }
                guard let mesh = SceneMesh(vertices: vertices, indices: binding.mesh.indices,
                                           materials: binding.mesh.materials, submeshes: binding.mesh.submeshes)
                else { throw RenderError.badCommand("Invalid neighbor pose") }
                result.append(.init(handle: .init(rawValue: UInt16(2+result.count)), mesh: mesh))
            }
            entries = result
        }

        func placement(_ observer: RigNeighbor) -> BoxSceneSnapshot.MeshPlacement? {
            let i = Int((observer.phase*Float(entries.count-1)/64).rounded())
            return .init(translation: [observer.x,0,lane], headingRadians: -.pi/2,
                         resource: entries[i].handle, actorID: .init(rawValue: 2))
        }
    }
}
