import simd

extension SkeletalBody {
    /// The root offset includes the caller's horizontal weight transfer and
    /// the smallest shared vertical correction for every supplied ankle.
    public struct Stance: Sendable {
        public let pose: Skeleton.Pose
        public let rootOffsetMetres: SIMD3<Float>
    }

    /// Fit one or two foot landmarks while allowing the pelvis to settle.
    /// The contacts, including a moving swing target, are in the same Y-up
    /// metre frame as the root. The caller owns terrain queries, step timing,
    /// lateral support and release. A failed fit never returns a partial pose.
    public func fittingStance(_ pose: Skeleton.Pose, contacts: [Contact],
                              horizontalShiftMetres: SIMD2<Float>, reserveMetres: Float,
                              maximumDropMetres: Float, positionToleranceMetres: Float,
                              angleToleranceRadians: Float) -> Stance? {
        guard (1...2).contains(contacts.count), simd_length(horizontalShiftMetres) <= 0.25,
              (0...0.1).contains(reserveMetres), (0...0.35).contains(maximumDropMetres),
              (0...0.05).contains(positionToleranceMetres), (0...Float.pi).contains(angleToleranceRadians),
              skeleton.joints.dropFirst().allSatisfy({ $0.parentIndex != nil }),
              let root = pose.locals.first, skeleton.globalMatrices(for: pose) != nil else { return nil }
        let shift = SIMD3<Float>(horizontalShiftMetres.x, 0, horizontalShiftMetres.y)
        func shifted(_ offset: SIMD3<Float>) -> Skeleton.Pose? {
            guard let moved = Skeleton.Transform(translation: root.translation + offset,
                rotationXYZW: root.rotationXYZW, scale: root.scale) else { return nil }
            var locals = pose.locals
            locals[0] = moved
            return skeleton.pose(localTransforms: locals)
        }
        guard let standing = shifted(shift) else { return nil }
        var goals = [(tip: Int, ankle: SIMD3<Float>)]()
        var drop: Float = 0
        for contact in contacts {
            guard let marker = landmarks.first(where: { $0.id == contact.landmarkID }),
                  let tip = skeleton.joints.firstIndex(where: { $0.id == marker.jointID })
            else { return nil }
            let ankle = contact.target - simd_quatf(vector: contact.orientationXYZW).act(marker.localPoint)
            guard let distance = skeleton.requiredDrop(for: standing,tip: tip,target: ankle,reserve: reserveMetres),
                  distance <= maximumDropMetres else { return nil }
            goals.append((tip, ankle))
            drop = max(drop,distance)
        }
        let offset = shift - SIMD3<Float>(0,drop,0)
        guard let base = shifted(offset) else { return nil }
        // A lower hip can pass the other ankle. Check the same reach
        // reserve after moving both legs, allowing one micrometre of roundoff.
        for goal in goals {
            guard let remaining = skeleton.requiredDrop(for: base, tip: goal.tip, target: goal.ankle,
                                                         reserve: reserveMetres),
                  remaining <= 0.000_001 else { return nil }
        }
        guard let result = fitting(base, contacts: contacts, positionToleranceMetres: positionToleranceMetres,
                                   angleToleranceRadians: angleToleranceRadians) else { return nil }
        return Stance(pose: result, rootOffsetMetres: offset)
    }
}
