import AegisCore
import Foundation
import simd

/// Native-depth reference for the rig lab's translating camera. Neither the
/// tested motion vectors nor the reactive mask participate in classification.
struct RigTrackingReference {
    static let width = 1280, height = 720
    static let count = width * height
    typealias Pixel = SIMD4<Float16>

    let camera: SceneCameraPose
    let depth, empty: [Float]

    static func linearRGB(_ pixel: Pixel) -> SIMD3<Float> {
        SIMD3(Float(pixel.x), Float(pixel.y), Float(pixel.z))
    }

    static func error(_ native: Pixel, _ baseline: Pixel, _ masked: Pixel, _ corrected: Pixel) -> SIMD3<Double> {
        func rgb(_ p: Pixel) -> SIMD3<Float> {
            let positive = simd_max(linearRGB(p), .zero)
            return positive / (1 + positive)
        }
        let reference = rgb(native)
        return SIMD3<Double>(Double(simd_reduce_add(abs(rgb(baseline) - reference))),
            Double(simd_reduce_add(abs(rgb(masked) - reference))),
            Double(simd_reduce_add(abs(rgb(corrected) - reference)))) / 3
    }

    func verifyHorizon(_ color: SIMD3<Float>, native: [Pixel], outputs: [[Pixel]]) throws {
        func error(_ sample: Pixel) -> Float {
            let rgb = SIMD3<Float>(Float(sample.x), Float(sample.y), Float(sample.z))
            return simd_reduce_max(abs(rgb - color))
        }
        var clear = 0
        for i in depth.indices where depth[i] == 1 {
            guard error(native[i]) <= 0.001 else { throw SnapshotLabSceneError.invalidFixture }
            clear += 1
        }
        // Fixed view of the open end of the shop, away from moving edges.
        let corner = 20 * Self.width + 1260
        guard clear >= 1000, depth[corner] == 1, outputs.allSatisfy({ error($0[corner]) <= 0.01 })
        else { throw SnapshotLabSceneError.invalidFixture }
    }

    struct Region: Encodable {
        private(set) var samples = 0
        private var sum = SIMD3<Double>.zero
        var means: SIMD3<Double> { sum / Double(samples) }

        mutating func include(_ error: SIMD3<Double>) {
            samples += 1
            sum += error
        }

        enum CodingKeys: String, CodingKey { case samples, baseline, masked, corrected }
        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(samples, forKey: .samples)
            try values.encode(means.x, forKey: .baseline)
            try values.encode(means.y, forKey: .masked)
            try values.encode(means.z, forKey: .corrected)
        }
    }

    struct Comparison: Encodable {
        var image = Region(), actor = Region(), revealed = Region()
        var actorCounts = [Int](), revealCounts = [Int]()
        var actorMotionCounts = [Int]()
        var maskedChanges = 0, correctedChanges = 0

        func verdict(corrected: Bool) -> String {
            guard maskedChanges > 0, !corrected || correctedChanges > 0 else { return "inconclusive" }
            let channel = corrected ? 2 : 1
            let accepted = [image, actor, revealed].allSatisfy {
                $0.samples > 0 && $0.means[channel] <= $0.means.x + 0.002
            } && (!corrected || revealed.means.z <= revealed.means.y)
            return accepted ? "passed" : "rejected"
        }
    }

    /// Project the current background into the previous view. Z is positive
    /// forward here. Both projections are symmetric, unjittered and parallel.
    private struct Translation {
        let delta: SIMD3<Float>
        let focal, scale, near: Float

        init(current: SceneCameraPose, prior: SceneCameraPose, projection: ScenePerspectiveProjection) throws {
            guard current.orientation == prior.orientation else { throw SnapshotLabSceneError.invalidFixture }
            let rotation = simd_quatf(vector: current.orientation.xyzw)
            delta = rotation.inverse.act(SIMD3<Float>(current.position.meters - prior.position.meters))
            focal = 0.5 * Float(height) / tan(0.5 * projection.verticalFieldOfViewRadians)
            near = projection.nearPlaneMeters
            scale = projection.farPlaneMeters / (projection.farPlaneMeters - near)
        }

        func project(_ position: SIMD2<Float>, depth z: Float) -> (SIMD2<Float>, Float)? {
            let distance = near * scale / (scale - z)
            let oldDistance = distance - delta.z
            guard oldDistance > near else { return nil }
            let center = SIMD2<Float>(Float(width)/2, Float(height)/2)
            let offset = position - center
            let old = center + (offset * distance + SIMD2(delta.x, -delta.y) * focal) / oldDistance
            guard old.x >= 0, old.y >= 0, old.x < Float(width), old.y < Float(height) else { return nil }
            return (old, scale * (1 - near / oldDistance))
        }

        func wasOccluded(_ pixel: Int, depth z: Float, prior: RigTrackingReference) -> Bool {
            let position = SIMD2<Float>(Float(pixel % width), Float(pixel / width)) + 0.5
            guard let (old, projected) = project(position, depth: z) else { return false }
            let i = Int(old.y) * width + Int(old.x)
            return prior.depth[i] + 0.0002 < projected && prior.empty[i] >= projected - 0.0002
        }
    }

    func measure(previous: Self, projection: ScenePerspectiveProjection, native: [Pixel],
                 baseline: [Pixel], masked: [Pixel], corrected: [Pixel],
                 vectors: [SIMD2<Float16>], inputDepth: [Float], jitter: SIMD2<Float>,
                 comparison: inout Comparison) throws {
        let shift = try Translation(current: camera, prior: previous.camera, projection: projection)
        // Camera motion alone can move every pixel. Require a separate
        // deformation signal inside the matched native actor silhouette.
        var animated = 0
        for i in vectors.indices {
            let raster = SIMD2<Float>(Float(i % 640), Float(i / 640))
            let p = (raster + 0.5 - jitter) * 2
            guard p.x >= 0, p.x < Float(Self.width), p.y >= 0, p.y < Float(Self.height) else { continue }
            let j = Int(p.y) * Self.width + Int(p.x)
            // A native silhouette may straddle this input sample. The
            // camera-only prediction must use the actual jittered depth.
            guard depth[j] + 0.0002 < empty[j], abs(depth[j] - inputDepth[i]) <= 0.0002,
                  let (old, _) = shift.project(p, depth: inputDepth[i]) else { continue }
            if simd_distance((old - p) * 0.5, SIMD2<Float>(vectors[i])) > 0.25 { animated += 1 }
        }
        guard animated > 20 else { throw SnapshotLabSceneError.invalidFixture }
        comparison.actorMotionCounts.append(animated)
        let priorActor = comparison.actor.samples, priorExposed = comparison.revealed.samples
        func different(_ a: Pixel, _ b: Pixel) -> Bool { a.x != b.x || a.y != b.y || a.z != b.z }
        for i in 0..<Self.count {
            if different(baseline[i], masked[i]) { comparison.maskedChanges += 1 }
            if different(masked[i], corrected[i]) { comparison.correctedChanges += 1 }
            let error = Self.error(native[i], baseline[i], masked[i], corrected[i])
            comparison.image.include(error)
            if depth[i] + Float.ulpOfOne/2 < empty[i] {
                comparison.actor.include(error)
            } else if depth[i] < 1 && abs(depth[i] - empty[i]) <= Float.ulpOfOne/2 &&
                        shift.wasOccluded(i, depth: depth[i], prior: previous) {
                comparison.revealed.include(error)
            }
        }
        let actors = comparison.actor.samples - priorActor
        let reveals = comparison.revealed.samples - priorExposed
        guard actors > 5000, reveals >= 20 else { throw SnapshotLabSceneError.invalidFixture }
        comparison.actorCounts.append(actors)
        comparison.revealCounts.append(reveals)
    }
}
