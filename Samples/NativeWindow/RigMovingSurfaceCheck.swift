import AegisCore
import AegisMetal
import simd

/// Evidence from the moving figure. Keep the original two guide metrics
/// separate from the response of the particles and their rendered vertices.
struct RigMovingSurfaceCheck: Encodable {
    typealias Layout = RigMovingSurfaces
    var pairOverlap = 0.0, proxyOverlap = 0.0
    var edgeError = 0.0, penetration = 0.0
    var strandSpread: Float = 0, layerGap: Float = .infinity
    var peakStep: Float = 0, residual: Float = 0, gpuError: Float = 0, pinError: Float = 0
    var strandPixels = 0, panelPixels = 0, shadingPixels = 0
    var fullTicks = 0, reducedTicks = 0
    var recovered = false

    mutating func measure(_ current: RigMotion, previous: RigMotion) throws {
        guard let detail = current.surfaces, let prior = previous.surfaces,
              detail.pose.locals.prefix(Layout.bodyCount).elementsEqual(current.pose.locals) else { throw RenderError.resources }
        if let report = detail.report {
            guard report.outcome == .simulated else {
                throw RenderError.badCommand("Unexpected surface fallback at \(current.sampleTime): \(report)")
            }
            pairOverlap = max(pairOverlap, report.peakPairOverlapMetres)
            proxyOverlap = max(proxyOverlap, report.peakProxyOverlapMetres)
            edgeError = max(edgeError, report.maximumConstraintErrorMetres)
            penetration = max(penetration, report.maximumPenetrationMetres)
            if current.sampleTime == Float(current.tick) {
                if current.secondary?.reduced == true { reducedTicks += 1 } else { fullTicks += 1 }
            }
        }
        let p = detail.points, last = prior.points
        var low = Float.infinity, high = -Float.infinity
        for i in p.indices {
            let delta = p[i] - detail.rest[i]
            if Layout.pinned(i) { pinError = max(pinError, simd_length(delta)) }
            peakStep = max(peakStep, simd_distance(p[i],last[i]))
            if current.tick == current.end { residual = max(residual, simd_length(delta)) }
            if i < Layout.hair && i.isMultiple(of: Layout.nodes) {
                low = min(low,delta.z)
                high = max(high,delta.z)
            }
            if i >= Layout.hair + Layout.sheet {
                layerGap = min(layerGap, p[i].z - p[i-Layout.sheet].z)
            }
        }
        strandSpread = max(strandSpread,high-low)
    }

    // Compare against solver points transformed by the carrier alone, not
    // the extra joint palette that generated the GPU result.
    mutating func checkAttachment(_ detail: Layout, globals: [simd_float4x4],
                                  vertices: UnsafePointer<SkinDeformationPass.Vertex>) {
        let p = detail.points
        for i in p.indices {
            let parent = (i < Layout.hair ? RigMotion.Bone.head : .chest).rawValue
            let local = detail.skin.skeleton.inverseBindMatrices[parent] * SIMD4(p[i],1)
            let point = vertices[detail.first + Layout.vertex(i)].point
            let error = simd_distance(point, globals[parent] * local)
            gpuError = max(gpuError,error)
            if Layout.pinned(i) { pinError = max(pinError,error) }
        }
    }

    func validate(end: Int, reduced: Int) throws {
        guard fullTicks + reducedTicks == end, reducedTicks == reduced,
              edgeError <= 0.0007, penetration <= 0.0001, layerGap >= 0.001,
              pinError <= 0.00001, gpuError <= 0.0001,
              peakStep <= 0.003, residual <= 0.001, strandSpread > 0.00025,
              strandPixels >= 10, panelPixels >= 10, shadingPixels >= 10, recovered
        else { throw RenderError.badCommand("Moving surface mismatch: \(self)") }
    }
}

extension RigMovingSurfaces {
    /// Reconstruct matched render controls without touching live playback.
    enum Control { case strands, panels, shading }

    func control(_ kind: Control) throws -> Skeleton.Pose {
        var locals = pose.locals
        for i in Self.bodyCount..<locals.count {
            let joint = skin.skeleton.joints[i]
            let hair = joint.parentIndex == RigMotion.Bone.head.rawValue
            if kind == .shading && !hair {
                // The panel's bind vertex is exactly at its pivot, so removing
                // rotation preserves position while freezing the surface basis.
                guard let flat = Skeleton.Transform(translation: locals[i].translation) else { throw RenderError.resources }
                locals[i] = flat
            } else if (kind == .strands && hair) || (kind == .panels && !hair) {
                locals[i] = joint.restLocal
            }
        }
        guard let control = skin.skeleton.pose(localTransforms: locals) else { throw RenderError.resources }
        return control
    }

    func verifyRecovery(body: Skeleton.Pose) throws {
        var copy = self
        guard let blocked = S.Sphere(center: rest[0], radiusMetres: 0.25) else { throw RenderError.resources }
        try copy.advance(body: body, seconds: RigMotion.delta, reduced: false, extraProxy: blocked)
        guard copy.report?.outcome == .skinnedFallback else { throw RenderError.badCommand("Missing forced fallback") }
        guard copy.points == rest else { throw RenderError.badCommand("Mismatch after restoring guide positions") }
        guard copy.pose.locals.prefix(Self.bodyCount).elementsEqual(body.locals),
              copy.pose.locals.dropFirst(Self.bodyCount).elementsEqual(skin.skeleton.joints.dropFirst(Self.bodyCount).map(\.restLocal))
        else { throw RenderError.badCommand("Exhaustion did not restore attached skin") }
        try copy.advance(body: body, seconds: RigMotion.delta, reduced: false)
        guard copy.report?.outcome == .simulated, copy.points != rest
        else { throw RenderError.badCommand("Surface did not recover") }
    }
}
