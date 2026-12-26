import simd

/// Opt-in, game-authored pose-space corrections for one bounded skin binding.
/// Corrections describe rest-space deltas and per-target wrinkle weights, not
/// replacement skeletal animation. Nothing is inferred from a character's body.
public struct PoseCorrectives: Sendable {
    public enum FacialChannel: Hashable, Sendable {
        case blink, smile, brow, jaw, round

        fileprivate var range: ClosedRange<Float> {
            self == .brow ? -1...1 : 0...1
        }

        fileprivate func value(_ sample: FacialPerformance.Sample?) -> Double {
            guard let sample else { return 0 }
            switch self {
            case .blink: return Double(sample.blink)
            case .smile: return Double(sample.smile)
            case .brow: return Double(sample.brow)
            case .jaw: return Double(sample.jaw)
            case .round: return Double(sample.round)
            }
        }
    }

    /// Compact radial support around an authored joint-local rotation or
    /// expression. The neutral value must be outside the open support.
    /// Rotation distances are shortest quaternion arcs, in radians.
    public enum Driver: Sendable {
        case rotation(jointID: UInt32, peakLocalXYZW: SIMD4<Float>, radiusRadians: Float)
        case expression(channel: FacialChannel, peak: Float, radius: Float)
    }

    /// Indices address the owning mesh's existing vertex order. Delta positions
    /// are in skeleton rest-space metres. Normal deltas are dimensionless.
    public struct Delta: Sendable {
        public let vertexIndex: Int
        public let position: SIMD3<Float>
        public let normal: SIMD3<Float>

        public init(vertexIndex: Int, position: SIMD3<Float>, normal: SIMD3<Float> = .zero) {
            self.vertexIndex = vertexIndex
            self.position = position
            self.normal = normal
        }
    }

    /// All drivers must be active for a combination shape. IDs also identify
    /// game-owned wrinkle maps. A target can be wrinkle-only or shape-only.
    public struct Target: Sendable {
        public let id: UInt32
        public let drivers: [Driver]
        public let deltas: [Delta]
        public let geometryStrength: Float
        public let wrinkleStrength: Float

        public init(id: UInt32, drivers: [Driver], deltas: [Delta] = [],
                    geometryStrength: Float = 1, wrinkleStrength: Float = 0) {
            self.id = id
            self.drivers = drivers
            self.deltas = deltas
            self.geometryStrength = geometryStrength
            self.wrinkleStrength = wrinkleStrength
        }
    }

    public struct Weight: Equatable, Sendable {
        public let id: UInt32
        public let geometry: Float
        public let wrinkle: Float
    }

    public struct Sample: Sendable {
        public let weights: [Weight]
        public let binding: SkinBinding
    }

    private enum BoundDriver: Sendable {
        case rotation(index: Int, peak: SIMD4<Double>, radius: Double)
        case expression(channel: FacialChannel, peak: Double, radius: Double)
    }

    private struct BoundTarget: Sendable {
        let target: Target
        let drivers: [BoundDriver]
    }

    public let skin: SkinBinding
    private let targets: [BoundTarget]
    package let peakDisplacement: Double
    package var targetCount: Int { targets.count }
    package var deltaCount: Int { targets.reduce(0) { $0 + $1.target.deltas.count } }
    package var creaseIDs: Set<UInt32> {
        Set(targets.compactMap { $0.target.wrinkleStrength > 0 ? $0.target.id : nil })
    }

    // Use the actual resident binding. Even an equivalent set of copied
    // material textures should not stay alive alongside the original.
    package func bound(to part: SkinBinding) -> Self? {
        guard part.skeleton.id == skin.skeleton.id, part.skeleton.joints == skin.skeleton.joints,
              part.influences == skin.influences, part.mesh == skin.mesh else { return nil }
        return Self(skin: part, targets: targets, peakDisplacement: peakDisplacement)
    }

    private init(skin: SkinBinding, targets: [BoundTarget], peakDisplacement: Double) {
        self.skin = skin
        self.targets = targets
        self.peakDisplacement = peakDisplacement
    }

    /// Admission is independent of runtime detail. In addition to per-target
    /// caps, bound the total sparse entries and worst-case additive deltas
    /// across every target touching a vertex. No caller-supplied value can
    /// raise these hard limits. The source binding is retained immutably.
    public init?(skin: SkinBinding, targets: [Target], maximumTargets: Int,
                 maximumDeltaEntries: Int, maximumPositionDeltaMetres: Float) {
        guard (1...32).contains(maximumTargets),
              (0...32_768).contains(maximumDeltaEntries),
              maximumPositionDeltaMetres.isFinite, maximumPositionDeltaMetres > 0,
              maximumPositionDeltaMetres <= 0.5,
              (1...maximumTargets).contains(targets.count),
              skin.skeleton.joints.count <= 256 else { return nil }
        let joints = skin.skeleton.joints
        let indices = Dictionary(uniqueKeysWithValues: joints.enumerated().map { ($1.id, $0) })
        var ids = Set<UInt32>()
        var remaining = maximumDeltaEntries
        var totalPosition = [Double](repeating: 0, count: skin.mesh.vertices.count)
        var totalNormal = totalPosition
        var bound: [BoundTarget] = []
        for target in targets.sorted(by: { $0.id < $1.id }) {
            guard ids.insert(target.id).inserted,
                  (1...4).contains(target.drivers.count),
                  (0...1).contains(target.geometryStrength),
                  (0...1).contains(target.wrinkleStrength),
                  (target.geometryStrength > 0 && !target.deltas.isEmpty) || target.wrinkleStrength > 0,
                  (target.geometryStrength > 0) == !target.deltas.isEmpty,
                  target.deltas.count <= min(remaining, skin.mesh.vertices.count) else { return nil }
            remaining -= target.deltas.count
            var drivers: [BoundDriver] = []
            var jointDrivers = Set<UInt32>()
            var facialDrivers = Set<FacialChannel>()
            for driver in target.drivers {
                switch driver {
                case let .rotation(jointID, peak, radius):
                    guard jointDrivers.insert(jointID).inserted, let i = indices[jointID],
                          let transform = Skeleton.Transform(rotationXYZW: peak),
                          radius.isFinite, radius > 0, radius <= Float.pi else { return nil }
                    let q = simd_normalize(SIMD4<Double>(transform.rotationXYZW))
                    let start = Self.distance(q, SIMD4<Double>(joints[i].restLocal.rotationXYZW))
                    guard start >= Double(radius) else { return nil }
                    drivers.append(.rotation(index: i, peak: q, radius: Double(radius)))
                case let .expression(channel, peak, radius):
                    guard facialDrivers.insert(channel).inserted, channel.range.contains(peak),
                          radius.isFinite, radius > 0,
                          radius <= abs(peak) else { return nil }
                    drivers.append(.expression(channel: channel, peak: Double(peak), radius: Double(radius)))
                }
            }
            var seen = Set<Int>()
            for delta in target.deltas {
                let i = delta.vertexIndex
                guard skin.mesh.vertices.indices.contains(i), seen.insert(i).inserted,
                      delta.position.indices.allSatisfy({ delta.position[$0].isFinite }),
                      delta.normal.indices.allSatisfy({ delta.normal[$0].isFinite }) else { return nil }
                let strength = Double(target.geometryStrength)
                totalPosition[i] += simd_length(SIMD3<Double>(delta.position)) * strength
                totalNormal[i] += simd_length(SIMD3<Double>(delta.normal)) * strength
                // Keep a conservative margin from collapsing the rest normal.
                guard totalPosition[i] <= Double(maximumPositionDeltaMetres),
                      totalNormal[i] <= 0.5 else { return nil }
            }
            bound.append(.init(target: target, drivers: drivers))
        }
        self.init(skin: skin, targets: bound, peakDisplacement: totalPosition.max() ?? 0)
    }

    private static func distance(_ peak: SIMD4<Double>, _ current: SIMD4<Double>) -> Double {
        // Chord length with sign canonicalization avoids acos instability
        // at small angles and treats q and -q as the same orientation.
        let q = simd_normalize(current)
        let near = simd_dot(peak, q) < 0 ? -q : q
        return 4 * atan2(simd_length(peak - near), simd_length(peak + near))
    }

    private static func window(distance: Double, radius: Double) -> Double {
        guard distance < radius else { return 0 }
        let t = 1 - distance / radius
        return t * t * (3 - 2 * t)
    }

    /// Cost is capped at 32 targets x 4 drivers. Results include inactive
    /// weights, ordered by target ID, so a material adapter can clear old
    /// wrinkles every sample. The caller owns the continuous detail fade.
    public func weights(for pose: Skeleton.Pose, facial: FacialPerformance.Sample? = nil,
                        detailWeight: Float = 1) -> [Weight]? {
        guard pose.skeletonID == skin.skeleton.id,
              pose.locals.count == skin.skeleton.joints.count,
              (0...1).contains(detailWeight) else { return nil }
        var result: [Weight] = []
        result.reserveCapacity(targets.count)
        for bound in targets {
            var activation = Double(detailWeight)
            for driver in bound.drivers {
                let distance: Double
                let radius: Double
                switch driver {
                case let .rotation(i, peak, r):
                    distance = Self.distance(peak, SIMD4<Double>(pose.locals[i].rotationXYZW))
                    radius = r
                case let .expression(channel, peak, r):
                    distance = abs(channel.value(facial) - peak)
                    radius = r
                }
                activation *= Self.window(distance: distance, radius: radius)
            }
            let target = bound.target
            result.append(.init(id: target.id,
                                geometry: Float(activation * Double(target.geometryStrength)),
                                wrinkle: Float(activation * Double(target.wrinkleStrength))))
        }
        return result
    }

    /// Bounded CPU reference path. Apply sparse deltas before the existing
    /// skinning palette, reconstruct an orthogonal tangent where present and
    /// preserve topology, influences and materials. The caller may retain
    /// the original binding or the last valid result on rejection.
    /// For GPU material integration use weights(for:) without mesh copying.
    public func sample(for pose: Skeleton.Pose, facial: FacialPerformance.Sample? = nil,
                       detailWeight: Float = 1) -> Sample? {
        sample(for: pose, facial: facial, detailWeight: detailWeight, trianglePolicy: .standard)
    }

    /// The caller selects the same triangle policy used for the original
    /// mesh. Small corrections must not invert a triangle, at either scale.
    public func sample(for pose: Skeleton.Pose, facial: FacialPerformance.Sample? = nil,
                       detailWeight: Float = 1, trianglePolicy: SceneMesh.TrianglePolicy) -> Sample? {
        guard let weights = weights(for: pose, facial: facial, detailWeight: detailWeight) else { return nil }
        guard weights.contains(where: { $0.geometry > 0 }) else {
            return Sample(weights: weights, binding: skin)
        }
        let mesh = skin.mesh
        guard let vertices = applying(weights, to: mesh.vertices),
              let corrected = SceneMesh(vertices: vertices, indices: mesh.indices,
                                        materials: mesh.materials, submeshes: mesh.submeshes,
                                        trianglePolicy: trianglePolicy),
              let binding = SkinBinding(skeleton: skin.skeleton, mesh: corrected, influences: skin.influences)
        else { return nil }
        return Sample(weights: weights, binding: binding)
    }

    /// The portrait stream has already posed the lids and mouth. Preserve
    /// orientation relative to that expression. Its transaction validates
    /// the complete mesh after any additional cloth and body edits.
    package func applying(_ weights: [Weight], to source: [SceneMesh.Vertex]) -> [SceneMesh.Vertex]? {
        let mesh = skin.mesh
        guard source.count == mesh.vertices.count, weights.count == targets.count,
              zip(targets, weights).allSatisfy({ item, weight in
                  item.target.id == weight.id && (0...item.target.geometryStrength).contains(weight.geometry)
              }) else { return nil }
        guard weights.contains(where: { $0.geometry > 0 }) else { return source }
        var positions = [SIMD3<Double>](repeating: .zero, count: mesh.vertices.count)
        var normals = positions
        var touched = [Bool](repeating: false, count: mesh.vertices.count)
        for (bound, weight) in zip(targets, weights) where weight.geometry > 0 {
            for delta in bound.target.deltas {
                let i = delta.vertexIndex
                positions[i] += SIMD3<Double>(delta.position) * Double(weight.geometry)
                normals[i] += SIMD3<Double>(delta.normal) * Double(weight.geometry)
                touched[i] = true
            }
        }
        var vertices = source
        for i in vertices.indices where touched[i] {
            let vertex = vertices[i]
            let p = SIMD3<Float>(SIMD3<Double>(vertex.position) + positions[i])
            // Position-only deltas must not change the supplied normal/tangent.
            if normals[i] == .zero {
                vertices[i] = SceneMesh.Vertex(position: p, normal: vertex.normal,
                                               uv: vertex.uv, tangent: vertex.tangent)
                continue
            }
            let n = simd_normalize(SIMD3<Double>(vertex.normal) + normals[i])
            var tangent: SIMD4<Float>?
            if let t = vertex.tangent {
                let xyz = SIMD3<Double>(Double(t.x), Double(t.y), Double(t.z))
                let projected = xyz - n * simd_dot(n, xyz)
                guard simd_length_squared(projected) > 1e-12 else { return nil }
                tangent = SIMD4(SIMD3<Float>(simd_normalize(projected)), t.w)
            }
            vertices[i] = SceneMesh.Vertex(position: p, normal: SIMD3<Float>(n),
                                           uv: vertex.uv, tangent: tangent)
        }
        return mesh.preservesWinding(vertices, relativeTo: source) ? vertices : nil
    }
}
