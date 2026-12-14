import AegisCore
import AegisMetal
import Foundation
import simd

extension RoomRoute {
    /// A full-view planar mirror beyond the back wall. The authored room and
    /// slab are entirely in front of the mirror, so no triangles cross it.
    func mirror(_ mesh: SceneMesh) async throws {
        let source = try scene()
        let view = source.views[0]
        let projection = view.projection
        let y = 1 / tan(projection.verticalFieldOfViewRadians / 2)
        let r = projection.farPlaneMeters / (projection.nearPlaneMeters - projection.farPlaneMeters)
        let matrix = simd_float4x4(columns: ([y / projection.aspectRatio, 0, 0, 0], [0, y, 0, 0],
            [0, 0, r, -1], [0, 0, projection.nearPlaneMeters * r, 0]))
        let plane = SIMD3<Float>(0, 0, -9)
        func reflection(_ eye: SIMD3<Float>) -> PlanarReflectionView? {
            var camera = matrix_identity_float4x4
            camera.columns.3 = SIMD4(-eye, 1)
            return PlanarReflectionView(viewProjection: matrix * camera, eye: eye, pointOnPlane: plane,
                                        normal: [0, 0, 1], clipOffset: 0.01)
        }
        func image(_ x: Float) async throws -> [UInt32] {
            guard let mirror = reflection([x, 1.45, -5]), mirror.eye == [x, 1.45, -13],
                  mesh.vertices.allSatisfy({ simd_dot(mirror.clipPlane, SIMD4($0.position, 1)) > 0 }),
                  let eye = Self.base.offset(by: SIMD3<Double>(mirror.eye)),
                  let turn = SceneRenderOrientation(xyzw: [0, 1, 0, 0]) else { throw RenderError.resources }
            let camera = SceneCameraPose(position: eye, orientation: turn)
            guard let reflected = SceneRenderView(identifier: view.identifier, previousCameraPose: camera,
                currentCameraPose: camera, projection: projection, worldOrigin: Self.base, maximumAxisOffsetMeters: 32,
                directionalLight: view.directionalLight),
                let snapshot = RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: [reflected],
                    instances: source.instances, budget: .init(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 4096)!)
            else { throw RenderError.resources }
            let data = try await draw(snapshot)
            // The ordinary camera preserves winding. Reverse the image to
            // restore the reflected winding without changing rasterizer state.
            var pixels = [UInt32](repeating: 0, count: 640 * 360)
            data.withUnsafeBytes { bytes in
                for i in pixels.indices {
                    let column = 639 - i % 640
                    pixels[i] = bytes.loadUnaligned(fromByteOffset: (i / 640 * 640 + column) * 4, as: UInt32.self)
                }
            }
            let row = pixels[180*640..<181*640]
            guard let left = row.firstIndex(where: { $0 != pixels[180*640] }),
                  let right = row.lastIndex(where: { $0 != pixels[180*640] }) else { throw RenderError.resources }
            for (edge, observed) in [(Float(-3), left % 640), (Float(3), right % 640 + 1)] {
                let clip = mirror.viewProjection * SIMD4<Float>(edge, 1.45, -3, 1)
                let predicted = 320 * (1 + clip.x / clip.w)
                let reference = 320 + (edge - x) * 180 * y / 10
                guard abs(predicted - reference) < 0.001, abs(Float(observed) - reference) <= 1 else {
                    throw RenderError.badCommand("Mirror wall edge \(observed) vs \(reference)")
                }
            }
            return pixels
        }
        let first = try await image(0)
        guard reflection([0, 1.45, -10]) == nil, try await image(1) != first,
              try await image(0) == first else { throw RenderError.badCommand("Room mirror recovery") }
        print("Planar room mirror, two views within one pixel, invalid eye rejected and reset")
    }
}
