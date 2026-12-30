import AegisCore
import AegisMetal
import simd

struct RigTailoringCheck: Encodable {
    var peakTravel = Array(repeating: Float(0), count: RigTailoring.Region.allCases.count)
    var gpuTravel = Array(repeating: Float(0), count: RigTailoring.Region.allCases.count)
    var crownTravel: Float = 0
    var seamError: Float = 0
    var tipTravel = Array(repeating: Float(0), count: RigTailoring.locks)
    var worstStep = -1, worstResidual = -1
    var pinError: Float = 0, peakStep: Float = 0, residual: Float = 0
    var edgeError = 0.0, penetration = 0.0
    var lockPixels = 0, jacketPixels = 0
    var recovered = false

    mutating func measure(_ detail: RigMovingSurfaces, _ prior: RigMovingSurfaces, ending: Bool) throws {
        guard let current = detail.tailoring, let previous = prior.tailoring else { throw RenderError.resources }
        if let report = current.report {
            guard report.outcome == .simulated else {
                throw RenderError.badCommand("Unexpected tailored fallback: \(report)")
            }
            edgeError = max(edgeError, report.maximumConstraintErrorMetres)
            penetration = max(penetration, report.maximumPenetrationMetres)
        }
        let p = current.positions, last = previous.positions
        for (i,site) in current.points.enumerated() {
            let d = simd_distance(p[i],current.rest[i])
            if site.joint == nil { pinError = max(pinError,d) }
            if site.region == .locks && i.isMultiple(of: 4) { tipTravel[i/4] = max(tipTravel[i/4],d) }
            peakTravel[site.region.rawValue] = max(peakTravel[site.region.rawValue],d)
            if simd_distance(p[i],last[i]) > peakStep { worstStep = i }
            if ending && d > residual { worstResidual = i }
            peakStep = max(peakStep,simd_distance(p[i],last[i]))
            if ending { residual = max(residual,d) }
        }
    }

    /// Compare rendered points to an independent reconstruction of the
    /// same pose with only the additional cage held at rest.
    mutating func checkGPU(_ detail: RigMovingSurfaces, volume: Bool,
                           vertices: UnsafePointer<SkinDeformationPass.Vertex>) throws {
        let skin = detail.skin
        guard let cage = detail.tailoring,
              let coat = skin.palette(for: try detail.control(.jacket)),
              let hair = skin.palette(for: try detail.control(.locks)) else { throw RenderError.resources }
        for site in cage.points where site.joint != nil {
            let i = site.anchor
            let p = try RigMeasurements.referencePoint(skin.mesh.vertices[i].position, row: skin.influences[i],
                palette: site.region == .locks ? hair : coat, volume: volume)
            let r = site.region.rawValue
            gpuTravel[r] = max(gpuTravel[r],simd_distance(p,vertices[i].point))
        }
        for i in cage.crown {
            let p = try RigMeasurements.referencePoint(skin.mesh.vertices[i].position, row: skin.influences[i],
                                                       palette: hair, volume: volume)
            crownTravel = max(crownTravel,simd_distance(p,vertices[i].point))
        }
        for i in stride(from: cage.crown.lowerBound,to: cage.crown.upperBound,by: 23) {
            seamError = max(seamError,simd_distance(vertices[i].point,vertices[i+22].point))
        }
        for part in skin.mesh.submeshes where part.material.rawValue == 0 {
            guard let first = skin.mesh.indices[part.indexRange].min().map(Int.init),
                  let last = skin.mesh.indices[part.indexRange].max().map(Int.init),
                  (last-first+1).isMultiple(of: 17) else { throw RenderError.resources }
            for i in stride(from: first,through: last,by: 17) {
                seamError = max(seamError,simd_distance(vertices[i].point,vertices[i+16].point))
            }
        }
    }

    mutating func checkRecovery(_ detail: RigMovingSurfaces, body: Skeleton.Pose) throws {
        var copy = detail
        try copy.advance(body: body, seconds: RigMotion.delta, reduced: false, blockTailoring: true)
        let first = RigMovingSurfaces.renderCount
        guard let blocked = copy.tailoring, blocked.report?.outcome == .skinnedFallback,
              blocked.positions == blocked.rest, copy.report?.outcome == .simulated,
              copy.pose.locals.dropFirst(first).elementsEqual(copy.skin.skeleton.joints.dropFirst(first).map(\.restLocal))
        else { throw RenderError.badCommand("Tailored fallback changed a seam") }
        try copy.advance(body: body, seconds: RigMotion.delta, reduced: false)
        guard let next = copy.tailoring, next.report?.outcome == .simulated, next.positions != next.rest
        else { throw RenderError.badCommand("Tailored solver did not recover") }
        recovered = true
    }

    func validate() throws {
        guard edgeError <= 0.0007, penetration <= 0.0001, peakStep <= 0.003, residual <= 0.001,
              crownTravel > 0.0001, seamError <= 0.00001, gpuTravel.allSatisfy({ $0 > 0.00025 }),
              pinError <= 0.00001, peakTravel.allSatisfy({ $0 > 0.00025 }),
              tipTravel.allSatisfy({ $0 > 0.00025 }), lockPixels >= 10, jacketPixels >= 10, recovered
        else { throw RenderError.badCommand("Tailored replay mismatch: \(self)") }
    }
}
