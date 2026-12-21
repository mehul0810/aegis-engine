import simd

extension Skeleton {
    /// Two rigid links below a common palm. The pad is a point in distal
    /// coordinates. Goal and bend direction are in the palm's local frame.
    public struct DigitContact: Sendable {
        public let distal: Int
        public let pad, goal, bendDirection: SIMD3<Float>
        public let maximumAngles: SIMD2<Float>

        /// Maximum angular departures from the two rest rotations in radians.
        public init?(distal: Int, pad: SIMD3<Float>, goal: SIMD3<Float>, bendDirection: SIMD3<Float>,
                     maximumAngles: SIMD2<Float>) {
            guard distal >= 0, pad.indices.allSatisfy({ pad[$0].isFinite && goal[$0].isFinite && bendDirection[$0].isFinite }),
                  simd_length_squared(pad).isNormal, simd_length_squared(bendDirection).isNormal,
                  (0...Float.pi).contains(maximumAngles.x), (0...Float.pi).contains(maximumAngles.y)
            else { return nil }
            self.distal = distal
            self.pad = pad
            self.goal = goal
            self.bendDirection = bendDirection
            self.maximumAngles = maximumAngles
        }
    }

    /// Fit all contacts, then blend each pair of links from the supplied
    /// animation pose with its own weight. Even zero-weight requests must
    /// be feasible. Pad tolerance applies to the fully fitted endpoint only.
    public func blendingDigits(_ source: Pose, palm: Int,
                               contacts: [(contact: DigitContact, weight: Float)],
                               toleranceMetres: Float) -> Pose? {
        guard (1...5).contains(contacts.count),
              contacts.allSatisfy({ (0...1).contains($0.weight) }),
              let held = fittingDigits(source, palm: palm, contacts: contacts.map { $0.contact },
                                       toleranceMetres: toleranceMetres) else { return nil }
        var locals = held.locals
        for (contact, weight) in contacts where weight < 1 {
            guard let base = joints[contact.distal].parentIndex else { return nil }
            for joint in [base, contact.distal] {
                let target = held.locals[joint]
                let start = source.locals[joint]
                if weight == 0 {
                    locals[joint] = start
                } else {
                    let rotation = simd_slerp(simd_quatf(vector: start.rotationXYZW),
                                              simd_quatf(vector: target.rotationXYZW), weight)
                    // Preserve exact rest offsets for subsequent rigid-link fits.
                    guard let local = Transform(translation: start.translation, rotationXYZW: rotation.vector)
                    else { return nil }
                    locals[joint] = local
                }
            }
            // A shortest arc crossing 180 degrees can exceed both endpoints.
            guard digitAngle(joints[base].restLocal, locals[base]) <= Double(contact.maximumAngles.x),
                  digitAngle(joints[contact.distal].restLocal, locals[contact.distal]) <= Double(contact.maximumAngles.y)
            else { return nil }
        }
        guard let result = pose(localTransforms: locals), globalMatrices(for: result) != nil else { return nil }
        return result
    }

    /// Fit up to five independent digits atomically. Resolve from the rest
    /// axes on every call to avoid accumulating twist on an already fitted hand.
    /// Blend the resulting pose separately during acquisition and release.
    public func fittingDigits(_ pose: Pose, palm: Int, contacts: [DigitContact],
                              toleranceMetres: Float) -> Pose? {
        guard joints.count <= 256, pose.skeletonID == id, pose.locals.count == joints.count,
              joints.indices.contains(palm), (1...5).contains(contacts.count),
              toleranceMetres.isFinite, toleranceMetres >= 0,
              globalMatrices(for: pose) != nil else { return nil }
        var ancestor: Int? = palm
        while let i = ancestor {
            guard pose.locals[i].scale == SIMD3(repeating: 1) else { return nil }
            ancestor = joints[i].parentIndex
        }
        var bases = Set<Int>()
        var locals = pose.locals
        for contact in contacts {
            let end = contact.distal
            guard joints.indices.contains(end), let base = joints[end].parentIndex,
                  joints[base].parentIndex == palm, bases.insert(base).inserted else { return nil }
            let a = joints[base].restLocal, b = joints[end].restLocal
            guard a.scale == SIMD3(repeating: 1), b.scale == a.scale,
                  locals[base].scale == a.scale, locals[end].scale == b.scale,
                  locals[base].translation == a.translation, locals[end].translation == b.translation else { return nil }
            let root = a.translation
            let first = simd_quatf(vector: a.rotationXYZW)
            let second = simd_quatf(vector: b.rotationXYZW)
            let upper = first.act(b.translation)
            let lower = (first * second).act(contact.pad)
            let middle = root + upper
            guard let solution = TwoBoneReach.solve(root: root, joint: middle, tip: middle + lower,
                target: contact.goal, bendDirection: contact.bendDirection) else { return nil }
            let proximal = simd_quatf(from: simd_normalize(upper),
                                     to: simd_normalize(solution.joint - root)) * first
            let relative = proximal.inverse.act(solution.tip - solution.joint)
            let distal = simd_quatf(from: simd_normalize(second.act(contact.pad)),
                                   to: simd_normalize(relative)) * second
            guard let p = Transform(translation: root, rotationXYZW: proximal.vector),
                  let d = Transform(translation: b.translation, rotationXYZW: distal.vector) else { return nil }
            let pad = root + simd_quatf(vector: p.rotationXYZW).act(b.translation +
                simd_quatf(vector: d.rotationXYZW).act(contact.pad))
            guard digitAngle(a,p) <= Double(contact.maximumAngles.x), digitAngle(b,d) <= Double(contact.maximumAngles.y),
                  simd_distance(SIMD3<Double>(pad), SIMD3<Double>(contact.goal)) <= Double(toleranceMetres)
            else { return nil }
            locals[base] = p
            locals[end] = d
        }
        guard let result = self.pose(localTransforms: locals), globalMatrices(for: result) != nil else { return nil }
        return result
    }

    private func digitAngle(_ rest: Transform, _ fitted: Transform) -> Double {
        let change = simd_quatd(vector: SIMD4<Double>(rest.rotationXYZW)).conjugate
            * simd_quatd(vector: SIMD4<Double>(fitted.rotationXYZW))
        return 2 * atan2(simd_length(change.imag), abs(change.real))
    }
}
