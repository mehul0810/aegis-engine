import simd

extension SkeletalClip {
    /// Explicit semantic mapping by caller-owned stable joint identifiers,
    /// not heuristics based on names, indices, or geometric proximity.
    public struct RetargetJoint: Sendable {
        public let sourceID: UInt32
        public let targetID: UInt32

        public init(sourceID: UInt32, targetID: UInt32) {
            self.sourceID = sourceID
            self.targetID = targetID
        }
    }

    /// Bake motion onto a different rigid rig with a complete, hierarchy-
    /// preserving joint map. The joint order and IDs, bind orientations and
    /// lengths may differ. Both rigs must already use the same coordinate
    /// convention. Relative rotation is transferred in skeleton space,
    /// preserving authored displacement on roots and target bind offsets on
    /// other joints. Scales and animated child offsets are not supported.
    ///
    /// The output samples every source key time, both clip endpoints and
    /// any additional caller-declared times. Interpolation between output
    /// samples is local TRS, not an exact continuous global-space solve.
    /// Refit or validate desired contacts separately before using a clip.
    public func retargeted(to target: Skeleton, mapping: [RetargetJoint],
                           additionalSampleTimes: [Double] = [],
                           maximumJoints: Int, maximumSourceKeyframes: Int,
                           maximumOutputKeyframes: Int) -> SkeletalClip? {
        let source = checkpointSkeleton
        let count = source.joints.count
        guard (1...256).contains(count), count <= maximumJoints,
              count == target.joints.count, mapping.count == count,
              keyframeCount <= maximumSourceKeyframes, maximumOutputKeyframes > 0,
              source.id != target.id || source.joints == target.joints else { return nil }
        let availableTimes = maximumOutputKeyframes / count
        guard availableTimes >= 2, additionalSampleTimes.count <= availableTimes else { return nil }

        let sourceIndices = Dictionary(uniqueKeysWithValues: source.joints.enumerated().map { ($1.id, $0) })
        let targetIndices = Dictionary(uniqueKeysWithValues: target.joints.enumerated().map { ($1.id, $0) })
        var sourceForTarget = [Int](repeating: -1, count: count)
        var mappedSources = Set<Int>()
        for pair in mapping {
            guard let sourceIndex = sourceIndices[pair.sourceID], let targetIndex = targetIndices[pair.targetID],
                  mappedSources.insert(sourceIndex).inserted, sourceForTarget[targetIndex] == -1 else { return nil }
            sourceForTarget[targetIndex] = sourceIndex
        }

        let one = SIMD3<Float>(repeating: 1)
        for (targetIndex, sourceIndex) in sourceForTarget.enumerated() {
            guard source.joints.indices.contains(sourceIndex),
                  source.joints[sourceIndex].restLocal.scale == one,
                  target.joints[targetIndex].restLocal.scale == one,
                  source.joints[sourceIndex].parentIndex
                    == target.joints[targetIndex].parentIndex.map({ sourceForTarget[$0] }) else { return nil }
        }

        var times: Set<Double> = [0, durationSeconds]
        for time in additionalSampleTimes {
            guard (0...durationSeconds).contains(time) else { return nil }
            times.insert(time)
            guard times.count <= availableTimes else { return nil }
        }
        for track in tracks {
            let joint = source.joints[track.jointIndex]
            for key in track.keyframes {
                guard key.transform.scale == one,
                      joint.parentIndex == nil || key.transform.translation == joint.restLocal.translation else {
                    return nil
                }
                times.insert(key.timeSeconds)
                guard times.count <= availableTimes else { return nil }
            }
        }

        let orderedTimes = times.sorted()
        let sourceRest = source.restPose
        let targetRest = target.restPose
        let sourceBindRotations = Self.retargetGlobalRotations(source, sourceRest)
        let targetBindRotations = Self.retargetGlobalRotations(target, targetRest)
        var keys = [[Keyframe]](repeating: [], count: count)
        for index in keys.indices { keys[index].reserveCapacity(orderedTimes.count) }

        for time in orderedTimes {
            guard let sampled = sample(at: time),
                  source.globalMatrices(for: sampled) != nil else { return nil }
            let sourceRotations = Self.retargetGlobalRotations(source, sampled)
            var targetRotations: [simd_quatd] = []
            var locals: [Skeleton.Transform] = []
            targetRotations.reserveCapacity(count)
            locals.reserveCapacity(count)

            for (targetIndex, sourceIndex) in sourceForTarget.enumerated() {
                let targetJoint = target.joints[targetIndex]
                // G' * inverse(G_bind) describes rotation in common skeleton
                // coordinates. Applying that delta to the target bind axes
                // avoids treating different local joint frames as identical.
                let delta = sourceRotations[sourceIndex] * sourceBindRotations[sourceIndex].conjugate
                let global = simd_normalize(delta * targetBindRotations[targetIndex])
                let localRotation = targetJoint.parentIndex.map { targetRotations[$0].conjugate * global } ?? global
                let rest = targetJoint.restLocal.translation
                let localTranslation: SIMD3<Float>
                if targetJoint.parentIndex == nil {
                    // Convert through Double so subtracting two finite Float
                    // roots does not overflow before applying the new origin.
                    let displacement = SIMD3<Double>(sampled.locals[sourceIndex].translation)
                        - SIMD3<Double>(sourceRest.locals[sourceIndex].translation)
                    localTranslation = SIMD3<Float>(SIMD3<Double>(rest) + displacement)
                } else {
                    localTranslation = rest
                }
                guard let local = Skeleton.Transform(translation: localTranslation,
                    rotationXYZW: SIMD4<Float>(simd_normalize(localRotation).vector)) else { return nil }
                keys[targetIndex].append(.init(timeSeconds: time, transform: local))
                locals.append(local)
                targetRotations.append(global)
            }
            guard let bakedPose = target.pose(localTransforms: locals),
                  target.globalMatrices(for: bakedPose) != nil else { return nil }
        }

        let baked = keys.enumerated().map { Track(jointIndex: $0.offset, keyframes: $0.element) }
        return SkeletalClip(skeleton: target, durationSeconds: durationSeconds, tracks: baked,
                            maximumKeyframes: maximumOutputKeyframes)
    }

    private static func retargetGlobalRotations(_ rig: Skeleton, _ pose: Skeleton.Pose) -> [simd_quatd] {
        var result: [simd_quatd] = []
        result.reserveCapacity(rig.joints.count)
        for (index, joint) in rig.joints.enumerated() {
            let rotation = simd_quatd(vector: SIMD4<Double>(pose.locals[index].rotationXYZW))
            let global = joint.parentIndex.map { result[$0] * rotation } ?? rotation
            result.append(simd_normalize(global))
        }
        return result
    }
}
