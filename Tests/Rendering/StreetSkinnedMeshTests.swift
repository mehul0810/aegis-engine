import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

final class StreetSkinnedMeshTests: XCTestCase {
    private func mesh(rotated: Bool = false) throws -> SceneMesh {
        let positions: [SIMD3<Float>] = [[-0.9, -0.35, 0], [0.9, -0.35, 0], [0.9, 0.35, 0], [-0.9, 0.35, 0]]
        let uv: [SIMD2<Float>] = [[0, 0], [1, 0], [1, 1], [0, 1]]
        let tangent: SIMD4<Float> = rotated ? [0, 1, 0, 1] : [1, 0, 0, 1]
        let vertices = zip(positions, uv).map { position, uv in
            let point: SIMD3<Float> = rotated ? [-position.y, position.x, position.z] : position
            return SceneMesh.Vertex(position: point, normal: [0, 0, 1], uv: uv, tangent: tangent)
        }
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.12, roughness: 0.65))
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [190, 130, 200, 255]))
        return try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                                       linearColor: [0.8, 0.22, 0.06], metallicRoughness: factors, normalMap: normal))
    }

    func testSkinProfileIntegratesCosineAndRejectsBadScales() throws {
        let handle = SceneMesh.MaterialHandle(rawValue: 1)
        let lengths = SIMD3<Double>(0.0036, 0.0016, 0.0009)
        for r in [0, -Double.infinity, Double.infinity, Double.nan, 0.001, 100.0] {
            XCTAssertNil(SkinDiffuseProfile(material: handle, radius: r, lengths: lengths))
        }
        for bad in [Double.nan, -Double.infinity, 0, -0.01, 0.5] {
            XCTAssertNil(SkinDiffuseProfile(material: handle, radius: 0.08, lengths: [0.003, bad, 0.001]))
        }
        let table = try XCTUnwrap(SkinDiffuseProfile(material: handle, radius: 0.08, lengths: lengths)).samples
        XCTAssertEqual(table.count, 129)
        XCTAssertTrue(table.allSatisfy { row in (0..<3).allSatisfy { (0...1).contains(row[$0]) } })
        XCTAssertGreaterThan(table[64].x, table[64].y)
        XCTAssertGreaterThan(table[64].y, table[64].z)
        for c in 0..<3 {
            // Separate midpoint integration in physical distance, over
            // eight standard deviations. At the terminator the positive
            // half of a ring integrates to sin(angle)/pi.
            var front = 0.0, grazing = 0.0
            for i in 0..<4096 {
                let r = (Double(i) + 0.5) / 512
                let weight = exp(-0.5*r*r) * r / 512
                let angle = r * lengths[c] / 0.08
                front += weight * cos(angle)
                grazing += weight * sin(angle) / .pi
            }
            XCTAssertEqual(Double(table[128][c]), front, accuracy: 0.0005)
            XCTAssertEqual(Double(table[64][c]), grazing, accuracy: 0.0005)
            XCTAssertEqual(table[0][c], 0)
            // Average over uniformly distributed incident light directions.
            var integral = 0.0
            for i in 0..<4096 {
                let cosine = (Double(i) + 0.5) / 2048 - 1
                let u = 64 + 64 * copysign(sqrt(abs(cosine)), cosine)
                let j = Int(u), t = u - Double(j)
                integral += Double(table[j][c]) * (1 - t) + Double(table[j+1][c]) * t
            }
            XCTAssertEqual(integral / 4096, 0.25, accuracy: 0.0005)
        }
    }

    private func planeReadback(_ renderer: StreetRenderer, scene: BoxSceneSnapshot, pose: Skeleton.Pose,
                               slot: Int?, plan: OffscreenFramePlan) throws -> Data {
        let frame = try StreetOffscreenBindings.allocate(plan: plan, device: renderer.queue.device)
        let cmd = try XCTUnwrap(renderer.queue.makeCommandBuffer())
        if let slot {
            XCTAssertEqual(try renderer.encodeSkinned(snapshot: scene, pose: pose, slot: slot,
                aspect: 1, pass: frame.makeScenePass(), command: cmd), .sceneEncoded)
        } else {
            XCTAssertTrue(renderer.encode(snapshot: scene, aspect: 1, pass: frame.makeScenePass(), command: cmd))
        }
        try frame.encodeReadback(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed)
        return Data(bytes: frame.readback.contents(), count: plan.readbackBytes)
    }

    func testSurfaceGradientsPreserveMappedDetailAndFilterObliqueSkin() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let plane = try mesh()
        let root = try XCTUnwrap(Skeleton.Transform())
        let rig = try XCTUnwrap(Skeleton(id: 42, joints: [.init(id: 1, parentIndex: nil, restLocal: root)], maximumJoints: 1))
        let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1, 0, 0, 0]))
        let handle = SceneMeshResourceTable.Handle(rawValue: 1)
        let other = SceneMeshResourceTable.Handle(rawValue: 2)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let probe = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: 8, height: 4,
                                    linearRGB: Array(repeating: [0.2, 0.2, 0.2], count: 32)))

        func draw(_ size: Int, probe: StreetDiffuseEnvironmentProbe?, finish: StreetMeshSkin.Finish? = nil) throws -> Data {
            // The one-texel oracle is the linear-light mean of every 2x2
            // cell in the checker. Only the colour map is sRGB.
            var color = [UInt8](), surface = [UInt8](), normals = [UInt8]()
            for i in 0..<(size * size) {
                let dark = (i / size + i % size).isMultiple(of: 2)
                let c: UInt8 = size == 1 ? 188 : (dark ? 0 : 255)
                let v: UInt8 = size == 1 ? 128 : (dark ? 64 : 192)
                color += [c, c, c, 255]
                surface += [255, v, 0, 255]
                normals += [v, 128, 240, 255]
            }
            let asset = try XCTUnwrap(SceneMesh(vertices: plane.vertices, indices: plane.indices, linearColor: [1,1,1],
                baseColor: try XCTUnwrap(.init(width: size, height: size, rgba: color)),
                metallicRoughness: plane.metallicRoughness,
                metallicRoughnessMap: try XCTUnwrap(.init(width: size, height: size, rgba: surface)),
                normalMap: try XCTUnwrap(.init(width: size, height: size, rgba: normals))))
            let binding = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: asset, influences: Array(repeating: row, count: 4)))
            let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: asset), .init(handle: other, mesh: asset)],
                                                              shareMaterialPipelines: true))
            var skin = StreetMeshSkin(handle: handle, binding: binding, framesInFlight: 2, budgetBytes: 4096)
            skin.usesSurfaceGradients = true
            if size == 1 {
                var invalid = skin
                invalid.diffusion = try XCTUnwrap(SkinDiffuseProfile(material: .init(rawValue: 99),
                    radius: 0.08, lengths: [0.0036, 0.0016, 0.0009]))
                XCTAssertThrowsError(try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                                       diffuseProbe: probe, meshTable: table, skin: invalid))
            }
            if let finish {
                let key = asset.materials[0].handle
                func reject(_ invalid: StreetMeshSkin, lighting: StreetDiffuseEnvironmentProbe?) {
                    XCTAssertThrowsError(try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                                           diffuseProbe: lighting, meshTable: table, skin: invalid))
                }
                skin.finishes[key] = finish
                reject(skin, lighting: nil)
                var missing = skin
                missing.finishes[.init(rawValue: 99)] = finish
                reject(missing, lighting: probe)
                var incompatible = skin
                incompatible.diffusion = try XCTUnwrap(SkinDiffuseProfile(material: key, radius: 0.08,
                    lengths: [0.0036, 0.0016, 0.0009]))
                if finish == .tissue { incompatible.fiberMaterial = key }
                reject(incompatible, lighting: probe)
                var plain = skin
                plain.usesSurfaceGradients = false
                reject(plain, lighting: probe)
                let mrOnly = try XCTUnwrap(SceneMesh(vertices: plane.vertices, indices: plane.indices,
                    linearColor: [1,1,1], metallicRoughness: plane.metallicRoughness,
                    metallicRoughnessMap: asset.metallicRoughnessMap))
                let mrBinding = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mrOnly, influences: binding.influences))
                let mrTable = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: mrOnly)]))
                var noFrame = StreetMeshSkin(handle: handle, binding: mrBinding, framesInFlight: 2, budgetBytes: 4096)
                noFrame.usesSurfaceGradients = true
                for role in [StreetMeshSkin.Finish.hair, .cornea] {
                    noFrame.finishes[key] = role
                    XCTAssertThrowsError(try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                                           diffuseProbe: probe, meshTable: mrTable, skin: noFrame))
                }
            }
            let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                               diffuseProbe: probe, meshTable: table, skin: skin)
            func render(_ resource: SceneMeshResourceTable.Handle, _ slot: Int? = nil) throws -> Data {
                let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: resource))
                let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [1, 0.4, 4], target: .zero, boxes: [], meshPlacements: [placement]))
                return try planeReadback(renderer, scene: scene, pose: rig.restPose, slot: slot, plan: plan)
            }
            let reference = try render(other)
            XCTAssertEqual(try render(handle), reference)
            let first = try render(handle, 0)
            XCTAssertEqual(try render(handle, 1), first)
            XCTAssertEqual(try render(other), reference)
            if finish != nil { XCTAssertNotEqual(first, reference) }
            return first
        }

        let plain = try draw(1, probe: probe)
        let tissue = try draw(1, probe: probe, finish: .tissue)
        // Identical textures, mesh and lighting. Vary only the fragment role.
        let iris = try draw(1, probe: probe, finish: .cornea)
        let lock = try draw(1, probe: probe, finish: .hair)
        let cloth = try draw(1, probe: probe, finish: .textile)
        XCTAssertNotEqual(tissue, plain)
        XCTAssertNotEqual(tissue, iris)
        XCTAssertNotEqual(tissue, lock)
        XCTAssertNotEqual(lock, cloth)
        XCTAssertEqual(try draw(1, probe: probe), plain)
        for lighting in [nil, probe] {
            let mean = try draw(1, probe: lighting)
            let distant = try draw(256, probe: lighting)
            let close = try draw(4, probe: lighting)
            var maxError = 0, contrast = 0
            for y in 60..<68 {
                for x in 52..<76 {
                    let i = (y * 128 + x) * 4
                    for c in i..<(i+3) {
                        maxError = max(maxError, abs(Int(mean[c]) - Int(distant[c])))
                        contrast = max(contrast, abs(Int(mean[c]) - Int(close[c])))
                    }
                }
            }
            XCTAssertLessThanOrEqual(maxError, 2)
            XCTAssertGreaterThan(contrast, 20)
        }
    }

    func testProbeLitSkinRecoversTheVisiblePlaneAtReversedNormals() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let plane = try mesh()
        let root = try XCTUnwrap(Skeleton.Transform())
        let rig = try XCTUnwrap(Skeleton(id: 42, joints: [.init(id: 1, parentIndex: nil, restLocal: root)], maximumJoints: 1))
        let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1, 0, 0, 0]))
        let handle = SceneMeshResourceTable.Handle(rawValue: 1)
        let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                                  playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [0,1.2,0], resource: handle))
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 64, height: 64, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))

        // Same visible triangles in every draw. Vary the smooth normal and
        // the tangent map independently. Read both sides of the diagonal.
        func sample(normal: SIMD3<Float> = [0,0,1], map: [UInt8] = [128,128,255,255],
                    coat: Float = 0, dark: Bool = false, checkStatic: Bool = false) throws -> [Int] {
            let vertices = plane.vertices.map {
                SceneMesh.Vertex(position: $0.position, normal: normal, uv: $0.uv, tangent: $0.tangent)
            }
            let asset = try XCTUnwrap(SceneMesh(vertices: vertices, indices: plane.indices,
                linearColor: [0.6,0.4,0.2], metallicRoughness: plane.metallicRoughness,
                normalMap: try XCTUnwrap(.init(width: 1, height: 1, rgba: map)),
                emissiveFactor: .zero, clearcoatFactor: coat, clearcoatRoughnessFactor: 0.2))
            let binding = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: asset, influences: Array(repeating: row, count: 4)))
            var skin = StreetMeshSkin(handle: handle, binding: binding, framesInFlight: 2, budgetBytes: 4096)
            skin.usesSurfaceGradients = true
            let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: asset)]))
            let probe = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: 8, height: 4,
                linearRGB: Array(repeating: dark ? .zero : [0.4,0.4,0.4], count: 32)))
            let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: layout,
                                               diffuseProbe: probe, meshTable: table, skin: skin)
            let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [0,1.2,dark ? -4 : 4], target: [0,1.2,0],
                                                       boxes: [], meshPlacements: [placement]))
            func pixels(_ slot: Int?) throws -> [Int] {
                let bytes = try planeReadback(renderer, scene: scene, pose: rig.restPose, slot: slot, plan: plan)
                return [28, 35].flatMap { x -> [Int] in
                    let i = (32 * 64 + x) * 4
                    return bytes[i..<(i+3)].map(Int.init)
                }
            }
            let result = try pixels(0)
            XCTAssertEqual(try pixels(1), result)
            if checkStatic { XCTAssertEqual(try pixels(nil), result) }
            return result
        }

        let reference = try sample(checkStatic: true)
        XCTAssertGreaterThan(reference.min() ?? 0, 20)
        // A valid positive tangent Z still points behind the eye when
        // tilted along the bitangent of a steep, forward-facing normal.
        let smooth = try sample(normal: [0,-0.8,-0.6])
        let mapped = try sample(normal: [0,0.8,0.6], map: [128,240,160,255])
        for recovered in [smooth, mapped] {
            XCTAssertLessThanOrEqual(zip(reference, recovered).map { abs($0 - $1) }.max() ?? 255, 3)
        }
        let wet = try sample(coat: 0.9, checkStatic: true)
        let recoveredWet = try sample(normal: [0,-0.8,-0.6], coat: 0.9)
        XCTAssertNotEqual(wet, reference)
        XCTAssertLessThanOrEqual(zip(wet, recoveredWet).map { abs($0 - $1) }.max() ?? 255, 3)
        XCTAssertNotEqual(try sample(map: [210,128,222,255], checkStatic: true), reference)
        // With the camera behind the plane, the visible side faces away
        // from the sun. An empty probe must leave it completely unlit.
        XCTAssertEqual(try sample(dark: true), Array(repeating: 0, count: 6))
    }

    func testLitSkinnedDrawKeepsStaticAndBindControlsAcrossQueuedFrames() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let rest = try XCTUnwrap(Skeleton.Transform())
        let skeleton = try XCTUnwrap(Skeleton(id: 1, joints: [.init(id: 1, parentIndex: nil, restLocal: rest)], maximumJoints: 1))
        let turn = try XCTUnwrap(Skeleton.Transform(rotationXYZW: [0, 0, sin(Float.pi / 4), cos(Float.pi / 4)]))
        let pose = try XCTUnwrap(skeleton.pose(localTransforms: [turn]))
        let asset = try mesh()
        let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1, 0, 0, 0]))
        let binding = try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: asset,
                                               influences: Array(repeating: row, count: asset.vertices.count)))
        let handle = SceneMeshResourceTable.Handle(rawValue: 13)
        let config = StreetMeshSkin(handle: handle, binding: binding, framesInFlight: 2, budgetBytes: 4096)
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: asset)]))
        let oracleTable = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: try mesh(rotated: true))]))
        let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                                  playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])
        let color = ToneMapPass.outputFormat
        let reference = try StreetRenderer(device: device, color: color, layout: layout, meshTable: table)
        let skinned = try StreetRenderer(device: device, color: color, layout: layout, meshTable: table, skin: config)
        let oracle = try StreetRenderer(device: device, color: color, layout: layout, meshTable: oracleTable)
        XCTAssertThrowsError(try StreetRenderer(device: device, color: color, layout: layout, meshTable: oracleTable, skin: config))
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [0, 1.2, 0], resource: handle))
        let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 1.2, 4], target: [0, 1.2, 0],
                                                   boxes: [], meshPlacements: [placement]))
        let empty = try XCTUnwrap(BoxSceneSnapshot(eye: scene.eye, target: scene.target, boxes: [], meshPlacements: []))
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 2 * 1024 * 1024))

        func encode(_ renderer: StreetRenderer, pose: Skeleton.Pose? = nil, slot: Int = 0)
            throws -> (any MTLCommandBuffer, StreetOffscreenBindings) {
            let frame = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            let pass = frame.makeScenePass()
            if let pose {
                XCTAssertEqual(try renderer.encodeSkinned(snapshot: scene, pose: pose, slot: slot, aspect: 1,
                                                         pass: pass, command: command), .sceneEncoded)
            } else {
                XCTAssertTrue(renderer.encode(snapshot: scene, aspect: 1, pass: pass, command: command))
            }
            try frame.encodeReadback(command)
            return (command, frame)
        }

        func pixels(_ work: (any MTLCommandBuffer, StreetOffscreenBindings)) -> Data {
            work.0.waitUntilCompleted()
            XCTAssertEqual(work.0.status, .completed)
            return Data(bytes: work.1.readback.contents(), count: plan.readbackBytes)
        }

        let old = try encode(reference)
        let disabled = try encode(skinned)
        let neutral = try encode(skinned, pose: skeleton.restPose, slot: 0)
        let animated = try encode(skinned, pose: pose, slot: 1)
        let expected = try encode(oracle)

        let noPlacement = try XCTUnwrap(skinned.queue.makeCommandBuffer())
        XCTAssertThrowsError(try skinned.encodeSkinned(snapshot: empty, pose: pose, slot: 0, aspect: 1,
                                                        pass: neutral.1.makeScenePass(), command: noPlacement))
        for work in [old, disabled, neutral, animated, expected] { work.0.commit() }
        let staticPixels = pixels(old)
        XCTAssertEqual(pixels(disabled), staticPixels)
        XCTAssertEqual(pixels(neutral), staticPixels)
        let posed = pixels(animated)
        XCTAssertNotEqual(posed, staticPixels)
        XCTAssertEqual(posed, pixels(expected))
    }
}
