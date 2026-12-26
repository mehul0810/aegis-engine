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
                guard let local = source.locals[joint].blendingDigit(to: held.locals[joint], weight: weight)
                else { return nil }
                locals[joint] = local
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

private extension Skeleton.Transform {
    /// Preserve the exact rest offsets needed by a subsequent rigid fit.
    func blendingDigit(to target: Self, weight: Float) -> Self? {
        if weight == 0 { return self }
        let q = simd_slerp(simd_quatf(vector: rotationXYZW), simd_quatf(vector: target.rotationXYZW), weight)
        return Self(translation: translation, rotationXYZW: q.vector)
    }
}

extension SkeletalBody {
    /// One authored finger or thumb shape. Angles run from the knuckle
    /// to the tip. Both axes are expressed in the palm's rest frame.
    public struct DigitCurl: Equatable, Sendable {
        public let tipJointID: UInt32
        public let bendAxis, spreadAxis: SIMD3<Float>
        public let bendsRadians: [Float]
        public let spreadRadians: Float
        public let weight: Float

        public init?(tipJointID: UInt32, bendAxis: SIMD3<Float>, bendsRadians: [Float],
                     spreadAxis: SIMD3<Float>, spreadRadians: Float, weight: Float = 1) {
            guard (2...3).contains(bendsRadians.count),
                  bendsRadians.allSatisfy({ (-Float.pi/2...Float.pi/2).contains($0) }),
                  (-Float.pi/4...Float.pi/4).contains(spreadRadians), (0...1).contains(weight),
                  abs(simd_length_squared(bendAxis) - 1) <= 1e-5,
                  abs(simd_length_squared(spreadAxis) - 1) <= 1e-5,
                  abs(simd_dot(bendAxis, spreadAxis)) <= 1e-5 else { return nil }
            self.tipJointID = tipJointID
            self.bendAxis = simd_normalize(bendAxis)
            self.bendsRadians = bendsRadians
            self.spreadAxis = simd_normalize(spreadAxis)
            self.spreadRadians = spreadRadians
            self.weight = weight
        }
    }

    /// Blend one to five independent digit shapes into a fresh animation
    /// sample before solving prop contact. Full targets are built from rest,
    /// so a captured pose is never used as the next tick's rest frame.
    /// Both full and blended poses must pass the body's joint limits.
    public func curlingDigits(_ source: Skeleton.Pose, palmJointID: UInt32,
                              curls: [DigitCurl]) -> Skeleton.Pose? {
        let joints = skeleton.joints
        guard (1...5).contains(curls.count), sample(source) != nil,
              let palm = joints.firstIndex(where: { $0.id == palmJointID }) else { return nil }
        var roots = Set<Int>()
        var full = source.locals
        var blends = [(Int, Float)]()
        for curl in curls {
            guard let tip = joints.firstIndex(where: { $0.id == curl.tipJointID }) else { return nil }
            var path = [tip]
            var next = joints[tip].parentIndex
            for _ in 1..<curl.bendsRadians.count {
                guard let i = next else { return nil }
                path.append(i)
                next = joints[i].parentIndex
            }
            guard next == palm, let root = path.last, roots.insert(root).inserted else { return nil }

            // A rotated bind joint changes the next local axis. Transport
            // the same palm axes through the rest chain. Applying the
            // posed ancestors again here would undo the upstream curl.
            var parent = simd_quatf(real: 1, imag: .zero)
            for (i, angle) in zip(path.reversed(), curl.bendsRadians) {
                let rest = joints[i].restLocal
                guard source.locals[i].translation == rest.translation else { return nil }
                let basis = simd_quatf(vector: rest.rotationXYZW)
                let fan = i == root ? curl.spreadRadians : 0
                if angle == 0 && fan == 0 {
                    full[i] = rest
                } else {
                    let turn = simd_quatf(angle: angle, axis: parent.inverse.act(curl.bendAxis))
                    let spread = simd_quatf(angle: fan, axis: curl.spreadAxis)
                    guard let local = Skeleton.Transform(translation: rest.translation,
                                                        rotationXYZW: (spread * turn * basis).vector)
                    else { return nil }
                    full[i] = local
                }
                if curl.weight < 1 { blends.append((i, curl.weight)) }
                parent = simd_normalize(parent * basis)
            }
        }
        guard let target = skeleton.pose(localTransforms: full), sample(target) != nil else { return nil }
        if blends.isEmpty { return target }
        for (i, weight) in blends {
            guard let local = source.locals[i].blendingDigit(to: full[i], weight: weight) else { return nil }
            full[i] = local
        }
        guard let result = skeleton.pose(localTransforms: full), sample(result) != nil else { return nil }
        return result
    }
}
