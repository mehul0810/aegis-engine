import AegisCore
import simd

extension CharacterLabAsset {
    // ACL3 shares a texture between the 17-pair scalp ribbons and
    // four-pair brows. Only the former should follow the hair shell.
    static func isScalp(_ mesh: SceneMesh) -> Bool {
        let slot = mesh.materials[0].handle.rawValue
        return slot == 5 || (slot == 6 && mesh.vertices.count.isMultiple(of: 34)
            && mesh.indices.count == mesh.vertices.count / 34 * 96)
    }

    enum PerformanceJoint: Int, CaseIterable {
        case jaw = 27, hair, fabric, leftArm, rightArm, leftTissue, rightTissue, leftCheek, rightCheek
        case leftDeltoid, rightDeltoid, forehead
        static let count = jaw.rawValue + allCases.count
    }

    /// Preserve every original joint index. Split an existing influence
    /// between the parent and its corrective child only where a slot is free.
    /// The parent and child have identical skinning matrices at rest.
    func performanceRig() throws -> CharacterLabAsset {
        guard joints.count == PerformanceJoint.jaw.rawValue else { throw Failure.invalidPack }
        var bones = rig.joints
        var positions = joints
        for control in PerformanceJoint.allCases {
            let parent: Int
            let pivot: V
            switch control {
            case .leftDeltoid, .rightDeltoid:
                parent = control == .leftDeltoid ? 8 : 18
                pivot = joints[parent]
            case .forehead:
                parent = 4
                pivot = (joints[14] + joints[24]) * 0.5 + V(0, 1.6, 0)
            case .jaw:
                parent = 4
                pivot = V(0, joints[11].y - 2.1, joints[4].z - 2)
            case .leftCheek, .rightCheek:
                parent = 4
                let left = control == .leftCheek
                pivot = joints[left ? 11 : 21] + V(left ? 1 : -1, -3.3, 0)
            case .hair: parent = 4; pivot = joints[4]
            case .fabric: parent = 1; pivot = joints[1]
            case .leftArm, .leftTissue: parent = 8; pivot = (joints[8] + joints[9]) * 0.5
            case .rightArm, .rightTissue: parent = 18; pivot = (joints[18] + joints[19]) * 0.5
            }
            guard let rest = Skeleton.Transform(translation: pivot - joints[parent]) else { throw Failure.invalidPack }
            bones.append(.init(id: UInt32(control.rawValue + 1), parentIndex: parent, restLocal: rest))
            positions.append(pivot)
        }
        guard let extended = Skeleton(id: rig.id ^ 0x41434c5f534f4654, joints: bones, maximumJoints: PerformanceJoint.count)
        else { throw Failure.invalidPack }

        func ramp(_ value: Float) -> Float {
            let x = min(1, max(0, value))
            return x * x * (3 - 2 * x)
        }
        func mask(_ p: V, _ slot: UInt16) -> (PerformanceJoint, Float)? {
            let eye = joints[11]
            if slot == 5 {
                // Pin the crown. Short hair gets less travel than longer locks.
                return (.hair, ramp((eye.y + 8 - p.y) / 14))
            }
            if (slot == 0 || slot == 1) && p.y > joints[3].y {
                // Depress a curved band above the brows, tapering before the temples.
                let brow = p - positions[PerformanceJoint.forehead.rawValue]
                let band = ramp(1 - abs(brow.y + 0.025 * p.x * p.x) / 0.74)
                if band > 0 && brow.z > -2 {
                    return (.forehead, band * ramp((5 - abs(p.x)) / 2) * ramp((brow.z + 2) / 1.5))
                }
                // Keep the cheek off the lid, mouth seam and jaw mask.
                let cheek: PerformanceJoint = p.x > 0 ? .leftCheek : .rightCheek
                let delta = p - positions[cheek.rawValue]
                let field = ramp(1 - abs(delta.x) / 2.6) * ramp(1 - abs(delta.y) / 1.65)
                if field > 0 && delta.z > -3 {
                    return (cheek, field * ramp((delta.z + 3) / 2))
                }
                let seam = eye.y - (name.hasPrefix("M") ? 7.7 : 6.8)
                let lower = ramp((seam + 0.5 - p.y) / 1.1)
                return (.jaw, lower * ramp((p.z - joints[4].z) / 7) * ramp((7 - abs(p.x)) / 4))
            }
            guard slot == 1 || slot == 2 else { return nil }
            if slot == 2 && abs(p.x) < 16 {
                let width = ramp((16 - abs(p.x)) / 7)
                let band = ramp(1 - abs(p.y - joints[1].y) / 12)
                return (.fabric, width * band * ramp((p.z - joints[1].z) / 5))
            }
            let arm: PerformanceJoint = p.x > 0 ? .leftArm : .rightArm
            let shoulder = arm == .leftArm ? 8 : 18
            let axis = joints[shoulder + 1] - joints[shoulder]
            let delta = p - joints[shoulder]
            let u = simd_dot(delta, axis) / simd_length_squared(axis)
            let radial = delta - u * axis
            // Reserve the proximal cap for shoulder lift, clear of the elbow mask.
            if u < 0.08 {
                let cap = ramp(1 - abs(u) / 0.08) * ramp((abs(p.x) - abs(joints[shoulder].x) + 1) / 4)
                return (arm == .leftArm ? .leftDeltoid : .rightDeltoid, cap)
            }
            let belly = ramp(1 - abs(u - 0.5) / 0.42)
            if radial.z < 0 {
                return (arm == .leftArm ? .leftTissue : .rightTissue, belly * ramp(-radial.z / 3))
            }
            return (arm, belly * ramp(radial.z / 3))
        }

        var parts = [(SceneRenderIdentifier, SkinBinding)]()
        for (id, binding) in bindings {
            let slot: UInt16 = Self.isScalp(binding.mesh) ? 5 : binding.mesh.materials[0].handle.rawValue
            var rows = binding.influences
            for index in rows.indices {
                guard let (control, amount) = mask(binding.mesh.vertices[index].position, slot), amount > 0,
                      let parent = bones[control.rawValue].parentIndex else { continue }
                var row = rows[index].weights
                var ids = rows[index].jointIndices
                guard let from = row.indices.first(where: { ids[$0] == UInt16(parent) && row[$0] > 0 }),
                      let to = row.indices.first(where: { row[$0] == 0 }) else { continue }
                ids[to] = UInt16(control.rawValue)
                row[to] = row[from] * amount
                row[from] -= row[to]
                guard let adjusted = SkinBinding.Influences(jointIndices: ids, weights: row)
                else { throw Failure.invalidPack }
                rows[index] = adjusted
            }
            guard let bound = SkinBinding(skeleton: extended, mesh: binding.mesh, influences: rows)
            else { throw Failure.invalidPack }
            parts.append((id, bound))
        }
        var result = CharacterLabAsset(name: name, detailed: detailed, height: height, joints: positions,
                                       rig: extended, bindings: parts)
        result.tissueLoops = try result.bakeTissue()
        return result
    }
}
