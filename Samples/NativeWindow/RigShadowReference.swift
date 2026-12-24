import AegisCore
import AegisMetal
import simd

/// Independent, flat pavement reference for the original level walk.
/// Uses CPU joint matrices and camera rays, never the GPU shadow map.
struct RigShadowReference: Encodable {
    typealias Pixel = RigTrackingReference.Pixel
    private typealias V = SIMD3<Float>
    private typealias Point = SIMD2<Float>
    private static let width = RigTrackingReference.width, height = RigTrackingReference.height

    private(set) var shadowPixels = [Int](), contactPixels = [Int]()
    private(set) var intersectionOverUnion = [Double]()
    private(set) var unshadowedGPUms = [Double]()
    private(set) var shadowError = RigTrackingReference.Region()

    private static func silhouette(_ skin: SkinBinding, motion: RigMotion, turn: simd_quatf, offset: V,
                                   light: V, camera: SceneCameraPose, focal: Float, volume: Bool) throws -> [Bool] {
        let failure = SnapshotLabSceneError.invalidFixture
        guard light.y > 0.1, skin.mesh.vertices.count <= 4096,
              let palette = skin.palette(for: motion.pose) else { throw failure }
        let eye = V(camera.position.meters), inverse = simd_quatf(vector: camera.orientation.xyzw).inverse
        var projected = [Point]()
        projected.reserveCapacity(skin.mesh.vertices.count)
        for (vertex, row) in zip(skin.mesh.vertices, skin.influences) {
            let local = try RigMeasurements.referencePoint(vertex.position, row: row, palette: palette, volume: volume)
            let point = turn.act(V(local.x, local.y, local.z)) + offset
            let ground = point - light * (point.y / light.y)
            let p = inverse.act(ground - eye)
            guard p.z < -0.1 else { throw failure }
            let xy = Point(Float(width)/2, Float(height)/2) + Point(p.x,-p.y) * (focal / -p.z)
            guard (0..<Float(width)).contains(xy.x), (0..<Float(height)).contains(xy.y) else { throw failure }
            projected.append(xy)
        }
        var mask = [Bool](repeating: false, count: width * height)
        var remaining = 4 * width * height
        func cross(_ a: Point, _ b: Point) -> Float { a.x * b.y - a.y * b.x }
        let indices = skin.mesh.indices
        for i in stride(from: 0, to: indices.count, by: 3) {
            let a = projected[Int(indices[i])], b = projected[Int(indices[i+1])], c = projected[Int(indices[i+2])]
            let determinant = cross(b - a, c - a)
            if abs(determinant) < 1e-6 { continue }
            let low = SIMD2<Int>(simd_min(a, simd_min(b,c)))
            let high = SIMD2<Int>(simd_max(a, simd_max(b,c)))
            remaining -= (high.x-low.x+1) * (high.y-low.y+1)
            guard remaining >= 0 else { throw failure }
            for y in low.y...high.y {
                for x in low.x...high.x where !mask[y * width + x] {
                    let d = Point(Float(x)+0.5, Float(y)+0.5) - a
                    let u = cross(d, c - a) / determinant
                    let v = cross(b - a, d) / determinant
                    if u >= 0, v >= 0, u + v <= 1 { mask[y * width + x] = true }
                }
            }
        }
        return mask
    }

    mutating func measure(reference: RigTrackingReference, view: SceneRenderView, motion: RigMotion,
                          skin: SkinBinding, volume: Bool, turn: simd_quatf, offset: SIMD3<Float>,
                          control: [Pixel], controlDepth: [Float], gpu: Double, native: [Pixel],
                          baseline: [Pixel], masked: [Pixel], corrected: [Pixel]) throws {
        let failure = SnapshotLabSceneError.invalidFixture
        guard reference.depth == controlDepth, let sun = view.directionalLight,
              let foot = motion.feet.first(where: { $0.planted }),
              let joints = skin.skeleton.globalMatrices(for: motion.pose),
              joints.indices.contains(foot.ankle.rawValue) else { throw failure }
        let joint = joints[foot.ankle.rawValue].columns.3
        let ankle = turn.act(V(joint.x, joint.y, joint.z)) + offset
        let focal = 0.5 * Float(Self.height) / tan(0.5 * view.projection.verticalFieldOfViewRadians)
        let projected = try Self.silhouette(skin, motion: motion, turn: turn, offset: offset,
            light: sun.directionTowardLight, camera: reference.camera, focal: focal, volume: volume)
        let eye = V(reference.camera.position.meters)
        let rotation = simd_quatf(vector: reference.camera.orientation.xyzw)
        var changed = 0, contact = 0, union = 0, overlap = 0
        for i in native.indices {
            if reference.depth[i] < reference.empty[i] {
                guard native[i] == control[i] else { throw failure }
                continue
            }
            let delta = RigTrackingReference.linearRGB(control[i]) - RigTrackingReference.linearRGB(native[i])
            guard simd_reduce_min(delta) >= -0.001 else { throw failure }
            let dark = simd_reduce_max(delta) > 0.01
            if projected[i] || dark { union += 1 }
            if projected[i] && dark { overlap += 1 }
            guard dark else { continue }
            changed += 1
            let x = Float(i % Self.width) + 0.5 - Float(Self.width)/2
            let y = Float(Self.height)/2 - Float(i / Self.width) - 0.5
            let ray = rotation.act(V(x, y, -focal))
            guard ray.y < 0 else { throw failure }
            let ground = eye - ray * (eye.y / ray.y)
            if simd_distance(ground, ankle) <= 0.20 { contact += 1 }
            shadowError.include(RigTrackingReference.error(native[i], baseline[i], masked[i], corrected[i]))
        }
        guard changed >= 500, contact >= 10, overlap * 10 >= union * 9 else {
            throw RenderError.badCommand("Posed shadow mismatch at tick \(motion.tick), \(changed) dark, \(contact) near foot, \(overlap)/\(union) overlap")
        }
        shadowPixels.append(changed)
        contactPixels.append(contact)
        intersectionOverUnion.append(Double(overlap) / Double(union))
        unshadowedGPUms.append(gpu)
    }
}
