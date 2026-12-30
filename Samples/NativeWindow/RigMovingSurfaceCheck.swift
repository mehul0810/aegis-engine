import AegisCore
import AegisMetal
import simd

/// Evidence from the moving figure. Keep the original two guide metrics
/// separate from the response of the particles and their rendered vertices.
struct RigMovingSurfaceCheck: Encodable {
    typealias Layout = RigMovingSurfaces
    var tailored: RigTailoringCheck?
    var guideCount = Layout.strands, ribbonCount = Layout.ribbons
    var ribbonTipTravel = [Float](repeating: 0, count: Layout.ribbons)
    var browOverlap = 0.0, jacketOverlap = 0.0, limbOverlap = 0.0
    var limbStep: Float = 0
    var limbFrameError: Float = 0, palmDeflection: Float = 0
    var palmOverlap: Double = 0
    var palmSamples = 0
    var palmClearance: Float = .infinity
    var pairOverlap = 0.0, proxyOverlap = 0.0
    var sweepCorrection = 0.0
    var edgeError = 0.0, penetration = 0.0
    var strandSpread: Float = 0, layerGap: Float = .infinity
    var peakStep: Float = 0, residual: Float = 0, gpuError: Float = 0, pinError: Float = 0
    var strandPixels = 0, panelPixels = 0, shadingPixels = 0
    var fullTicks = 0, reducedTicks = 0
    var recovered = false

    mutating func measure(_ current: RigMotion, previous: RigMotion) throws {
        guard let detail = current.surfaces, let prior = previous.surfaces,
              detail.pose.locals.prefix(Layout.bodyCount).elementsEqual(current.pose.locals) else { throw RenderError.resources }
        try tailored?.measure(detail, prior, ending: current.tick == current.end)
        if let report = detail.report {
            guard report.outcome == .simulated else {
                throw RenderError.badCommand("Unexpected surface fallback at \(current.sampleTime): \(report)")
            }
            pairOverlap = max(pairOverlap, report.peakPairOverlapMetres)
            sweepCorrection = max(sweepCorrection, report.maximumSweepCorrectionMetres)
            proxyOverlap = max(proxyOverlap, report.peakProxyOverlapMetres)
            let peaks = report.peakCapsuleOverlapsMetres
            guard peaks.count == RigSurfaceContacts.limbs.upperBound else { throw RenderError.resources }
            browOverlap = max(browOverlap, peaks[0])
            jacketOverlap = max(jacketOverlap, peaks[RigSurfaceContacts.torso].max() ?? 0)
            limbOverlap = max(limbOverlap, peaks[RigSurfaceContacts.limbs].max() ?? 0)
            for c in detail.contacts.capsules[RigSurfaceContacts.limbs] {
                limbStep = max(limbStep, simd_distance(c.start,c.previous.start), simd_distance(c.end,c.previous.end))
            }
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
        // Both copies of each limb must map back to the same fitted joints.
        typealias Bone = RigMotion.Bone
        var slot = RigSurfaceContacts.limbs.lowerBound
        for parent in [Bone.head, .chest] {
            let carrier = globals[parent.rawValue] * detail.skin.skeleton.inverseBindMatrices[parent.rawValue]
            for side in [[Bone.leftShoulder,.leftElbow,.leftHand], [.rightShoulder,.rightElbow,.rightHand]] {
                let hand = globals[side[2].rawValue]
                let joints = side.map { globals[$0.rawValue].columns.3 } + [hand * SIMD4(RigMotion.palmOffset,1)]
                for segment in 0..<3 {
                    let c = detail.contacts.capsules[slot]
                    limbFrameError = max(limbFrameError,
                        simd_distance(carrier * SIMD4(c.start,1), joints[segment]),
                        simd_distance(carrier * SIMD4(c.end,1), joints[segment+1]))
                    slot += 1
                }
            }
        }
        let p = detail.points
        let head = Bone.head.rawValue
        let carrier = globals[head] * detail.skin.skeleton.inverseBindMatrices[head]
        for strip in ribbonTipTravel.indices {
            let tip = detail.first + strip * 2 * Layout.nodes
            let root = tip + 2 * (Layout.nodes-1)
            func displacement(_ index: Int) -> Float {
                let rest = detail.skin.mesh.vertices[index].position
                return simd_distance(vertices[index].point, carrier * SIMD4(rest,1))
            }
            ribbonTipTravel[strip] = max(ribbonTipTravel[strip], displacement(tip))
            pinError = max(pinError, displacement(root))
        }
        for i in p.indices {
            let parent = (i < Layout.hair ? RigMotion.Bone.head : .chest).rawValue
            let local = detail.skin.skeleton.inverseBindMatrices[parent] * SIMD4(p[i],1)
            let point = vertices[detail.first + Layout.vertex(i)].point
            let error = simd_distance(point, globals[parent] * local)
            gpuError = max(gpuError,error)
            if Layout.pinned(i) { pinError = max(pinError,error) }
        }
    }

    /// The normal reach is out in front of the body. On two copies of the
    /// same gust frame, bring the fitted right palm to the outer hem or
    /// stop it short. Only the contacting take should displace the jacket.
    mutating func checkPalm(_ motion: RigMotion) throws -> Skeleton.Pose {
        typealias V = SIMD3<Float>
        let chest = RigMotion.Bone.chest.rawValue
        guard var pressed = motion.surfaces, let globals = motion.rig.globalMatrices(for: motion.pose)
        else { throw RenderError.resources }
        let carrier = globals[chest] * motion.rig.inverseBindMatrices[chest]
        let hem = Layout.hair + Layout.sheet
        let points = pressed.points
        // Approach the raised fold on the hand's own side. Reaching over
        // the far corner would drive the wider cuff through the jacket.
        let right = (hem+Layout.columns/2+1)..<(hem+Layout.columns)
        guard let index = right.max(by: { points[$0].z < points[$1].z })
        else { throw RenderError.resources }
        // Fingers point across the hem, thumb up. Angle the thumb away
        // from the fabric and keep the elbow outside the wrist.
        let reach = simd_quatf(angle: -1.25, axis: RigMotion.x)
            * simd_quatf(angle: -.pi/2, axis: RigMotion.z)
        let orientation = simd_quatf(carrier) * reach
        let pole = carrier * SIMD4<Float>(1,-0.3,0.15,0)
        let bend = V(pole.x,pole.y,pole.z)
        let palm = RigSurfaceContacts.limbs.upperBound - 1
        let radius = pressed.contacts.capsules[palm].radiusMetres
        func step(_ surface: inout Layout, gap: Float) throws -> Double {
            let target = carrier * SIMD4(points[index] + V(0,0,radius+gap),1)
            guard let touch = SkeletalBody.Contact(landmarkID: UInt32(RigMotion.Bone.rightHand.rawValue),
                    target: V(target.x,target.y,target.z), orientationXYZW: orientation.vector, bendDirection: bend),
                  let pose = motion.body.fitting(motion.pose, contacts: [touch],
                    positionToleranceMetres: 0.00001, angleToleranceRadians: 0.001)
            else { throw RenderError.badCommand("Palm contact control could not reach hem") }
            try surface.advance(body: pose, seconds: RigMotion.delta, reduced: motion.secondary?.reduced == true)
            guard let report = surface.report else { throw RenderError.resources }
            guard report.outcome == .simulated else {
                throw RenderError.badCommand("Palm contact failed at gap \(gap), point \(index): \(report)")
            }
            return report.peakCapsuleOverlapsMetres[palm]
        }
        guard try step(&pressed, gap: 0.012) == 0 else { throw RenderError.resources }
        var clear = pressed
        let control = try step(&clear, gap: 0.005)
        palmOverlap = try step(&pressed, gap: -0.001)
        palmDeflection = clear.points[index].z - pressed.points[index].z
        let pose = pressed.pose
        guard control == 0, palmOverlap > 0.00005, palmDeflection > 0.0001,
              try step(&pressed, gap: 0.012) == 0 else {
            throw RenderError.badCommand("Palm test failed: control \(control), overlap \(palmOverlap), displacement \(palmDeflection)")
        }
        return pose
    }

    /// Check the actual skinned hand against the rendered front triangles,
    /// independently of the palm capsule. Samples use chest-local depth.
    mutating func checkPressedVertices(_ output: SkinDeformationPass.Output,
                                       binding: SkinBinding, pose: Skeleton.Pose) throws {
        guard let globals = binding.skeleton.globalMatrices(for: pose),
              let panel = binding.mesh.submeshes.last,
              panel.material.rawValue == RigStudy.Surface.flap.rawValue else { throw RenderError.resources }
        let chest = globals[RigMotion.Bone.chest.rawValue].inverse
        let vertices = output.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
        typealias V = SIMD3<Float>
        func point(_ index: Int) -> V {
            let p = chest * vertices[index].point
            return V(p.x,p.y,p.z)
        }
        let hand = binding.influences.indices.filter {
            Int(binding.influences[$0].jointIndices.x) == RigMotion.Bone.rightHand.rawValue
        }.map(point)
        let indices = binding.mesh.indices
        func area(_ a: V, _ b: V) -> Float { a.x*b.y - a.y*b.x }
        for t in stride(from: panel.indexRange.lowerBound, to: panel.indexRange.upperBound, by: 3) {
            let a = point(Int(indices[t]))
            let ab = point(Int(indices[t+1])) - a, ac = point(Int(indices[t+2])) - a
            let det = area(ab,ac)
            guard det > 1e-8 else { throw RenderError.badCommand("Folded panel projection") }
            for p in hand {
                let u = area(p-a,ac)/det, v = area(ab,p-a)/det
                if u >= 0 && v >= 0 && u+v <= 1 {
                    let depth = a.z + u*ab.z + v*ac.z
                    palmClearance = min(palmClearance,p.z-depth)
                    palmSamples += 1
                }
            }
        }
        guard palmSamples >= 8, (0...0.015).contains(palmClearance) else {
            throw RenderError.badCommand("Hand over hem: \(palmSamples) samples, gap \(palmClearance)")
        }
    }

    func validate(end: Int, reduced: Int) throws {
        guard fullTicks + reducedTicks == end, reducedTicks == reduced,
              edgeError <= 0.0007, penetration <= 0.0001, layerGap >= 0.001,
              pinError <= 0.00001, gpuError <= 0.0001, limbFrameError <= 0.00001,
              limbStep > 0.001, browOverlap > 0.000001, jacketOverlap > 0.000001, sweepCorrection > 0.000001,
              ribbonTipTravel.allSatisfy({ $0 > 0.00025 }),
              peakStep <= 0.003, residual <= 0.001, strandSpread > 0.00025,
              strandPixels >= 10, panelPixels >= 10, shadingPixels >= 10, recovered
        else { throw RenderError.badCommand("Moving surface mismatch: \(self)") }
    }
}

extension RigMovingSurfaces {
    /// Reconstruct matched render controls without touching live playback.
    enum Control { case strands, panels, shading, locks, jacket }

    func control(_ kind: Control) throws -> Skeleton.Pose {
        var locals = pose.locals
        for i in Self.bodyCount..<locals.count {
            let joint = skin.skeleton.joints[i]
            let hair = joint.parentIndex == RigMotion.Bone.head.rawValue
            if i >= Self.renderCount {
                if (kind == .locks && hair) || (kind == .jacket && !hair) { locals[i] = joint.restLocal }
            } else if kind == .shading && !hair {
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
