import AegisCore
@testable import AegisMetal
import Metal
import simd
import XCTest

/// The subject is a calibrated patch in metres, with no external resources.
final class PortraitRigTests: XCTestCase {
    private let id = SceneRenderIdentifier(rawValue: 1)!
    private let anatomy = PortraitAnatomy(
        negativeEye: [-0.031,0,0], positiveEye: [0.031,0,0], globeRadius: 0.012,
        irisRadius: 0.0055, lidHalfWidth: 0.012, upperOpening: 0.004, lowerOpening: 0.004,
        mouth: [0,-0.058,0.026], mouthHalfWidth: 0.021)!
    private let profile = SkinDiffuseProfile(material: .init(rawValue: 1), radius: 22, lengths: [2,1,0.6])!
    private let skeleton = Skeleton(id: 123, joints: [
        .init(id: 0, parentIndex: nil, restLocal: .init()!)
    ], maximumJoints: 1)!

    private func part(eye: Bool = false, tiny: Bool = false, normal: SIMD3<Float> = [0,0,1],
                      tint: SIMD3<Float> = .one, atZ: Float = 0.018, atX: Float = 0,
                      alpha: UInt8 = 171, paletteUV: SIMD2<Float>? = nil,
                      reverse: Bool = false, eyeZ: Float = 0.012) throws -> SkinBinding {
        let c: SIMD3<Float> = eye ? anatomy.positiveEye + [0,0,eyeZ] : [atX,0.036,atZ]
        let r: Float = tiny ? 0.0004 : (eye ? 0.005 : 0.022)
        let vertices = [SIMD2<Float>(0,0),[1,0],[1,1],[0,1]].map { uv in
            SceneMesh.Vertex(position: c + SIMD3(2*uv-1,0)*r, normal: normal, uv: paletteUV ?? uv)
        }
        let image = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [143,90,58,alpha]))
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: tint,
            baseColor: image, metallicRoughness: .init(metallic: 0, roughness: 0.6),
            clearcoatFactor: eye ? 1 : 0, clearcoatRoughnessFactor: 0.17))
        let indices: [UInt16] = reverse ? [0,2,1,0,3,2] : [0,1,2,0,2,3]
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: indices,
            materials: [material], submeshes: [.init(indexRange: 0..<6, material: material.handle)!],
            trianglePolicy: .fineDetail))
        let influence = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
        return try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: mesh,
                                           influences: Array(repeating: influence, count: 4)))
    }

    private func atlas(alpha: UInt8 = 255) throws -> PortraitRig.FaceAtlas {
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [151,117,251,143]))
        let pixel: [UInt8] = [91,131,157,alpha]
        return try XCTUnwrap(.init(edge: 2, pigment: pixel+pixel+pixel+pixel, normalRoughness: normal))
    }

    private func make(_ binding: SkinBinding, _ fit: PortraitRig?, eye: Bool = false,
                      bytes: Int = 1<<20, textures: Int = 3, shadow: Bool = false) throws -> SceneSnapshotRenderer {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 1, maximumInstances: 1,
            maximumResourceBytes: bytes, maximumTextures: textures, maximumDrawCalls: shadow ? 2 : 1))
        let surface: SceneSnapshotRenderer.PortraitMaterial
        switch fit?.regions[id] {
        case .garment, .hair: surface = .fiber
        default: surface = eye ? .eye : .complexion(profile)
        }
        return try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, staticMeshes: [],
            parts: [(id,binding)], portrait: [id:surface], rig: fit,
            skinShadow: shadow ? try XCTUnwrap(SceneSnapshotSkinShadow(radiusMeters: 1)) : nil, budget: budget)
    }

    private func draw(_ renderer: SceneSnapshotRenderer, eye: Bool = false, abandon: Bool = false,
                      atmosphere: SceneAtmosphere? = nil, intensity: Float = 3, fieldOfView: Float? = nil,
                      pose: Skeleton.Pose? = nil, keyDirection: SIMD3<Float> = [0.6,0.3,1],
                      blocker: SceneSunBlocker? = nil, shadow: Bool = false, expectLight: Bool = true,
                      additionalPart: SceneRenderIdentifier? = nil, scale: Float = 1,
                      litOffsetY: Double? = nil, mirrorX: Bool = false,
                      localLights: SceneLocalLightSet? = nil, omitKey: Bool = false) throws -> [UInt8] {
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let offset = SIMD3<Double>(0, litOffsetY ?? 0, 0)
        let object = try XCTUnwrap(WorldPosition(meters: offset))
        let lights = try localLights ?? litOffsetY.map { _ in
            let lamp = try XCTUnwrap(WorldPosition(meters: offset + [0,0.12,0.2]))
            let fill = try XCTUnwrap(SceneLocalLight(identifier: id, position: lamp, linearColor: .one,
                                                      intensity: 0.000001, rangeMeters: 1))
            return try XCTUnwrap(SceneLocalLightSet([fill]))
        }
        let placement = SIMD3<Float>(mirrorX ? -scale : scale, scale, scale)
        let body = try XCTUnwrap(SceneRenderPose(position: object, orientation: .identity, scale: placement))
        let instances = [id,additionalPart].compactMap { $0 }.map { part in
            SceneRenderInstance(identifier: part, entityIdentifier: part, meshIdentifier: part,
                                previousPose: body, currentPose: body)
        }
        let at: SIMD3<Double> = eye ? [mirrorX ? -0.031 : 0.031,0,0.13] : [0,0.036,0.24]
        let position = try XCTUnwrap(WorldPosition(meters: at * Double(scale) + offset))
        let camera = SceneCameraPose(position: position, orientation: .identity)
        let lens = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: fieldOfView ?? (eye ? 0.12 : 0.25),
            aspectRatio: 1, nearPlaneMeters: 0.055, farPlaneMeters: 10))
        let key = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: keyDirection,
                                                             linearColor: .one, intensity: intensity))
        let view = try XCTUnwrap(SceneRenderView(identifier: id, previousCameraPose: camera,
            currentCameraPose: camera, projection: lens, worldOrigin: origin,
            maximumAxisOffsetMeters: litOffsetY == nil ? 16 : 2048, directionalLight: omitKey ? nil : key))
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: instances.count,
                                                               maximumLogicalBytes: 16384))
        let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [view], instances: instances, budget: budget, localLights: lights, atmospheres: atmosphere.map { [id:$0] } ?? [:],
            rain: nil, glazing: nil, bouncePanels: [], sunBlockers: blocker.map { [$0] } ?? []))
        let size = 64
        func target(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                width: size, height: size, mipmapped: false)
            descriptor.storageMode = format == .depth32Float ? .private : .shared
            descriptor.usage = .renderTarget
            return try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
        }
        let color = try target(.bgra8Unorm_srgb)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = try target(.depth32Float)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let stats = try renderer.encode(snapshot: snapshot, viewIdentifier: id, pass: pass, frame: frame,
                                         multipartPose: pose ?? skeleton.restPose)
        XCTAssertEqual(stats.drawCalls, instances.count * (shadow && intensity > 0 ? 2 : 1))
        XCTAssertEqual(stats.submittedLocalLights, lights == nil ? 0 : 1)
        if abandon {
            XCTAssertThrowsError(try renderer.applyPortrait(.neutral)) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .frameResourcesBusy)
            }
            return []
        }
        try frame.submit()
        try frame.waitUntilCompleted()
        XCTAssertEqual(frame.status, .completed)
        var result = [UInt8](repeating: 0, count: size*size*4)
        color.getBytes(&result, bytesPerRow: size*4, from: MTLRegionMake2D(0,0,size,size), mipmapLevel: 0)
        if expectLight && intensity > 0 { XCTAssertGreaterThan(result[(size*size/2+size/2)*4+2], 0) }
        return result
    }

    func testBodyChartSocketOcclusionFollowsBindSpaceAndReleases() throws {
        let binding = try part()
        let renderer = try make(binding, nil)
        let cost = renderer.logicalResourceByteCount
        // This patch is centred at (0, .036, .018) in bind space. Place
        // the same patch on each socket, then in front of the opening.
        func render(_ x: Float, _ depth: Float, _ strength: Float = 1,
                    key: SIMD3<Float> = [0.6,0.3,1], y: Float = 0) throws -> [UInt8] {
            let look = try XCTUnwrap(SceneSnapshotRenderer.PortraitAppearance(
                surface: .neck, eyeMidpointCM: [-x, 0.036 - y, 0.018 - depth], scale: .one,
                maturity: 0, weathering: 0, freckles: 0, pattern: 0, creases: 0,
                silver: 0, iris: 0, lightness: 0, irisPattern: 0, rim: 0, complexion: strength))
            try renderer.editParts([id: .init(vertices: binding.mesh.vertices, appearance: look)])
            return try draw(renderer, keyDirection: key)
        }
        let outside = try render(6, 0)
        let socket = try render(3.02, 0)
        let red = (32*64+32)*4+2
        XCTAssertGreaterThan(socket[red], 0)
        XCTAssertLessThan(Int(socket[red]) + 12, Int(outside[red]))
        XCTAssertEqual(try render(-3.02, 0), socket)
        let middle = try render(3.02, 0, 0.5)
        XCTAssertGreaterThan(middle[red], socket[red])
        XCTAssertLessThan(middle[red], outside[red])
        XCTAssertEqual(try render(3.02, 2), outside)
        XCTAssertEqual(try render(3.02, -2.5), outside)
        XCTAssertEqual(try render(3.02, 0, y: 3), outside)
        // A key pointing down the opening still reaches the tissue.
        let axial = try render(3.02, 0, key: [0,0,1])
        let reference = try render(6, 0, key: [0,0,1])
        XCTAssertGreaterThan(Int(axial[red])*2, Int(reference[red]))
        XCTAssertLessThan(Int(reference[red])-Int(axial[red]), Int(outside[red])-Int(socket[red]))
        XCTAssertEqual(try render(3.02, 0, 0), try render(6, 0, 0))
        XCTAssertEqual(try render(3.02, 0), socket)
        let fallback = try draw(renderer, omitKey: true)
        let matched = try draw(renderer, keyDirection: [-0.64,0.74,0.33])
        XCTAssertEqual(Int(fallback[red]), Int(matched[red]), accuracy: 1)
        // A local-only light is independent of the studio key and sky.
        let dark = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 0,
            reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false,
            skylight: .init(zenith: .zero, ground: .zero)))
        let at = try XCTUnwrap(WorldPosition(meters: [0.1,0.036,0.22]))
        let lamp = try XCTUnwrap(SceneLocalLight(identifier: id, position: at, linearColor: .one,
                                                 intensity: 0.18, rangeMeters: 1))
        let lights = try XCTUnwrap(SceneLocalLightSet([lamp]))
        let local = try draw(renderer, atmosphere: dark, intensity: 0, localLights: lights)
        XCTAssertGreaterThan(local[red], 0)
        _ = try render(6, 0)
        XCTAssertEqual(try draw(renderer, atmosphere: dark, intensity: 0, localLights: lights), local)
        XCTAssertEqual(renderer.logicalResourceByteCount, cost)
    }

    func testRigidPortraitRejectsScaleAndReleasesItsFrameForRecovery() throws {
        let binding = try part()
        let linear = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face]))
        let rigid = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face],
                                              deformation: .rigidDualQuaternion))
        let control = try make(binding,linear)
        let renderer = try make(binding,rigid)
        let original = try draw(renderer)
        XCTAssertEqual(try draw(control),original)
        let scaled = try XCTUnwrap(skeleton.pose(localTransforms: [.init(scale: [1.2,1,1])!]))
        XCTAssertThrowsError(try draw(renderer, pose: scaled))
        XCTAssertEqual(try draw(renderer),original)
        XCTAssertNotEqual(try draw(control, pose: scaled),original)
    }

    // Integrate the engine's direct GGX term over a unit white hemisphere.
    // Uniform light directions are independent of the half-vector fit in the shader.
    private func hemisphericalReturn(cosView v: Double, roughness: Double) -> Double {
        let count = 256
        let a2 = pow(roughness, 4)
        let glancing = sqrt(1-v*v)
        let gv = v + sqrt(a2 + (1-a2)*v*v)
        var total = 0.0
        for y in 0..<count {
            let l = (Double(y) + 0.5) / Double(count)
            let side = glancing * sqrt(1-l*l)
            let gl = l + sqrt(a2 + (1-a2)*l*l)
            for x in 0..<count {
                let azimuth = (Double(x) + 0.5) * .pi / Double(count)
                let vh = sqrt((1 + v*l + side*cos(azimuth)) * 0.5)
                let nh = (v + l) / (2 * vh)
                let f = 0.04 + 0.96 * pow(1-vh, 5)
                let d = 1 + (a2-1)*nh*nh
                total += f * l / (d*d*gl*gv)
            }
        }
        return 2*a2*total / Double(count*count)
    }

    func testFittedSkinInUniformSkyMatchesIntegratedLightAtGrazingAndHeadOn() throws {
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .exposedSkin]))
        let sky = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 0,
            reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false,
            skylight: .init(zenith: .one, ground: .one)))
        let center = 4*(64*32+32)
        let cases: [(Double, UInt8)] = [(0.04,171), (0.19,171), (0.52,171), (0.95,171), (0.12,116), (0.12,231)]
        for (cosine, alpha) in cases {
            let normal = SIMD3<Float>(Float(sqrt(1-cosine*cosine)), 0, Float(cosine))
            // No tint, dye or key light. Only the substrate and its thin oil film return the sky.
            let skin = try part(normal: normal, tint: .zero, alpha: alpha)
            let renderer = try make(skin, fit)
            let skyOnly = try draw(renderer, atmosphere: sky, intensity: 0)
            let roughness = min(0.81, max(0.44, Double(alpha)/255.0 - 0.057))
            let substrate = hemisphericalReturn(cosView: cosine, roughness: roughness)
            let oil = 0.035 * hemisphericalReturn(cosView: cosine, roughness: 0.36)
            let expected = substrate * (1-oil) + oil
            for index in center..<(center+3) {
                let encoded = Double(skyOnly[index])/255
                let linear = pow((encoded + 0.055) / 1.055, 2.4)
                // Includes the half-pixel offset of the centre ray, 8-bit quantization and fit error.
                XCTAssertEqual(linear, expected, accuracy: 0.01, "N.V = \(cosine)")
            }
            if cosine == 0.04 {
                let legacy = try draw(make(skin, nil), atmosphere: sky, intensity: 0)
                XCTAssertGreaterThan(legacy[center], 220)
                XCTAssertEqual(try draw(renderer, intensity: 0)[center], 0)
            }
        }
    }

    func testFittedSkinKeepsTheSameLightAcrossGrazingNormals() throws {
        let sky = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 0,
            reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false,
            skylight: .init(zenith: [0.49,0.55,0.67], ground: [0.19,0.16,0.15])))
        for region in [PortraitRig.Region.exposedSkin, .face] {
            let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: region]))
            // Both smooth normals point down, on opposite sides of the view
            // tangent. Neither should suddenly see the upper sky or the key.
            let offsets: [Float] = [-0.012, 0.012]
            let patches = try offsets.map { z in
                try make(part(normal: [0, -sqrt(1-z*z), z]), fit)
            }
            let center = 4*(64*32+32)
            let key = SIMD3<Float>(-0.7,0.82,1)
            let ground = try draw(patches[0], atmosphere: sky, intensity: 0, keyDirection: key)
            for patch in patches {
                let lit = try draw(patch, atmosphere: sky, intensity: 2.9, keyDirection: key)
                for index in center..<(center+3) {
                    XCTAssertGreaterThan(ground[index], 35)
                    XCTAssertLessThanOrEqual(abs(Int(lit[index]) - Int(ground[index])), 3)
                }
            }

            // A dim local lamp selects the eye-relative path. Near the
            // tangent, both sides of the lighting call must use that view.
            let z: Float = 0.001775
            let patch = try make(part(normal: [0, -sqrt(1-z*z), z]), fit)
            let near = try draw(patch, atmosphere: sky, intensity: 2.9, keyDirection: key, litOffsetY: 0)
            let far = try draw(patch, atmosphere: sky, intensity: 2.9, keyDirection: key, litOffsetY: 1792)
            for index in center..<(center+3) {
                XCTAssertLessThanOrEqual(abs(Int(near[index]) - Int(ground[index])), 3)
                XCTAssertLessThanOrEqual(abs(Int(far[index]) - Int(near[index])), 3)
            }
        }
    }

    func testRolledEnamelKeepsAConsistentShadowUnderTheBitingEdge() throws {
        func atmosphere(_ level: Float) throws -> SceneAtmosphere {
            try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 0,
                reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false,
                skylight: .init(zenith: SIMD3<Float>(repeating: level), ground: .init(repeating: 0.24*level))))
        }
        let sky = try atmosphere(1), black = try atmosphere(0)
        let take = try XCTUnwrap(FacialPerformance(expressions: [], visemes: [.init(tick: 0, jaw: 0.72)],
                                                    maximumKeys: 1))
        let pose = try XCTUnwrap(PortraitExpression(sample: XCTUnwrap(take.sample(at: 0))))
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .upperTeeth]))
        let center = 4*(64*32+32)
        for z: Float in [-0.012,0.012] {
            let binding = try part(normal: [0,-sqrt(1-z*z),z], paletteUV: [0.5,0.56])
            let renderer = try make(binding,fit)
            try renderer.applyPortrait(pose)
            let noLight = try draw(renderer, atmosphere: black, intensity: 0)
            let ambient = try draw(renderer, atmosphere: sky, intensity: 0)
            let key = try draw(renderer, atmosphere: sky, intensity: 3, keyDirection: [0,0.89,0.4])
            for i in center..<(center+3) {
                XCTAssertEqual(noLight[i],0)
                XCTAssertGreaterThan(ambient[i],15)
                XCTAssertLessThanOrEqual(abs(Int(key[i])-Int(ambient[i])),3)
            }
        }
    }

    func testUnresolvedSkinGrainUsesBindFootprintAfterScaling() throws {
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .exposedSkin]))
        let renderer = try make(part(), fit)
        // Same projected patch and view rays in both cases. Each pixel covers
        // 0.31 mm in the rest mesh, even on an instance at one quarter scale.
        let full = try draw(renderer, fieldOfView: 0.09)
        let small = try draw(renderer, fieldOfView: 0.09, scale: 0.25)
        let difference = zip(full, small).map { abs(Int($0) - Int($1)) }
        XCTAssertLessThanOrEqual(difference.max() ?? 255, 1)
    }

    func testSkinVisibilityBindsTheFinalPartsAndOnlyDimsIndirectLight() throws {
        let other = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let receiver = try part(tiny: true, normal: [0.6, 0, 0.8])
        let cover = try part(normal: [0, 0, -1], atZ: 0.038, atX: 0.024)
        let parts = [(id, receiver), (other, cover)]
        let rig = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .exposedSkin, other: .face],
                                            trianglePolicy: .fineDetail))
        let baked = try XCTUnwrap(rig.bakingSkinVisibility(for: parts, radiusMetres: 0.08,
                                                           strength: 1, maximumPairs: 32))
        let reversed = try XCTUnwrap(rig.bakingSkinVisibility(for: parts.reversed(), radiusMetres: 0.08,
                                                              strength: 1, maximumPairs: 32))
        XCTAssertEqual(baked.skinVisibility[id]?.samples, reversed.skinVisibility[id]?.samples)
        XCTAssertNil(rig.bakingSkinVisibility(for: parts, radiusMetres: 0.08, strength: 1, maximumPairs: 31))
        XCTAssertNil(rig.bakingSkinVisibility(for: [parts[0], parts[0]], radiusMetres: 0.08, strength: 1, maximumPairs: 32))
        XCTAssertNil(rig.bakingSkinVisibility(for: parts, radiusMetres: .nan, strength: 1, maximumPairs: 32))
        XCTAssertNil(rig.bakingSkinVisibility(for: parts, radiusMetres: 0.08, strength: .infinity, maximumPairs: 32))
        let hair = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .face, other: .hair]))
        XCTAssertNil(hair.bakingSkinVisibility(for: parts, radiusMetres: 0.08, strength: 1, maximumPairs: 32))
        let clear = try XCTUnwrap(baked.bakingSkinVisibility(for: parts, radiusMetres: 0.004,
                                                             strength: 1, maximumPairs: 32))
        XCTAssertEqual(clear.skinVisibility[id]?.samples, [255, 255, 255, 255])

        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        func scene(_ fit: PortraitRig, first: SkinBinding) throws -> SceneSnapshotRenderer {
            try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, staticMeshes: [],
                parts: [(id, first), (other, cover)], portrait: [id: .complexion(profile), other: .complexion(profile)],
                rig: fit, budget: .standard)
        }
        XCTAssertThrowsError(try scene(baked, first: part(tiny: true, atZ: 0.015))) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidPose)
        }
        let original = try scene(rig, first: receiver)
        let shaded = try scene(baked, first: receiver)
        XCTAssertEqual(original.logicalResourceByteCount, shaded.logicalResourceByteCount)
        func light(_ color: SIMD3<Float>) throws -> SceneAtmosphere {
            try XCTUnwrap(.init(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 0,
                reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false,
                skylight: .init(zenith: color, ground: color)))
        }
        // The cover is offset in X, so it cannot occlude the receiver in the depth buffer.
        let direct = try light(.zero), sky = try light(.one)
        let center = 4*(64*32+32)+2
        let before = try draw(original, atmosphere: sky, intensity: 0, fieldOfView: 0.02, additionalPart: other)
        let after = try draw(shaded, atmosphere: sky, intensity: 0, fieldOfView: 0.02, additionalPart: other)
        XCTAssertGreaterThan(Int(before[center]) - Int(after[center]), 10)
        XCTAssertGreaterThan(after[center], 0)
        XCTAssertEqual(try draw(original, atmosphere: direct, fieldOfView: 0.02, additionalPart: other),
                       try draw(shaded, atmosphere: direct, fieldOfView: 0.02, additionalPart: other))
        let outsideRange = try scene(clear, first: receiver)
        XCTAssertEqual(try draw(outsideRange, atmosphere: sky, intensity: 0, fieldOfView: 0.02,
                                additionalPart: other), before)
    }

    func testSkinHorizonOnlyAttenuatesBakedLocalGrazingLight() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let other = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let skin = try part(tiny: true)
        // The second patch spans x = 2...46 mm, 6 mm above the first.
        // A lamp at (200, 0, 30) mm relative to the centre ray meets
        // the patch at x = 40 mm. An overhead ray misses it.
        let cover = try part(normal: [0,0,-1],atZ: 0.024,atX: 0.024)
        let parts = [(id,skin),(other,cover)]
        let sky = try blackSky()
        let centre = 4*(64*32+32)+2
        let spot = try XCTUnwrap(SceneSpotCone(direction: [-1,0,-0.15],innerCosine: 0.9,outerCosine: 0.7))
        func lamp(_ x: Double, _ z: Double, range: Float = 1, spot: SceneSpotCone? = nil) throws -> SceneLocalLightSet {
            let p = try XCTUnwrap(WorldPosition(meters: [x,0.036,0.018+z]))
            let light = try XCTUnwrap(SceneLocalLight(identifier: id,position: p,linearColor: .one,
                                                      intensity: 4,rangeMeters: range,spotCone: spot))
            return try XCTUnwrap(SceneLocalLightSet([light]))
        }
        func scene(_ fit: PortraitRig, parts: [(SceneRenderIdentifier,SkinBinding)] = parts) throws -> SceneSnapshotRenderer {
            try SceneSnapshotRenderer(device: device,color: .bgra8Unorm_srgb,staticMeshes: [],
                parts: parts,portrait: [id:.complexion(profile),other:.complexion(profile)],
                rig: fit,budget: .standard)
        }
        func render(_ r: SceneSnapshotRenderer, _ source: SceneLocalLightSet?) throws -> [UInt8] {
            try draw(r,atmosphere: sky,intensity: 0,fieldOfView: 0.02,additionalPart: other,localLights: source)
        }
        // At the silhouette the shading normal is reflected toward the
        // camera. The contact horizon must keep the posed normal. The
        // ray crosses the 6 mm plane at x = 3 mm and has zero elevation.
        let tangent = try part(tiny: true,normal: simd_normalize(SIMD3<Float>(2,0,-1)))
        let folded = [(id,tangent),(other,cover)]
        let base = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.exposedSkin,other:.face],
                                             trianglePolicy: .fineDetail))
        let bakedFold = try XCTUnwrap(base.bakingSkinVisibility(for: folded,radiusMetres: 0.08,
                                                                strength: 1,maximumPairs: 32))
        let closed = try XCTUnwrap(bakedFold.usingSkinVisibilityForLocalLights(true))
        let source = try lamp(0.1,0.2)
        let before = try render(scene(bakedFold,parts: folded),source)
        let after = try render(scene(closed,parts: folded),source)
        XCTAssertGreaterThan(before[centre],40)
        XCTAssertLessThan(after[centre],before[centre]/4)
        for region in [PortraitRig.Region.face,.exposedSkin] {
            let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:region,other:.face],
                                                trianglePolicy: .fineDetail))
            XCTAssertNil(fit.usingSkinVisibilityForLocalLights(true))
            let baked = try XCTUnwrap(fit.bakingSkinVisibility(for: parts,radiusMetres: 0.08,
                                                               strength: 1,maximumPairs: 32))
            let limited = try XCTUnwrap(baked.usingSkinVisibilityForLocalLights(true))
            let off = try XCTUnwrap(limited.usingSkinVisibilityForLocalLights(false))
            let rebaked = try XCTUnwrap(limited.bakingSkinVisibility(for: parts,radiusMetres: 0.08,
                                                                     strength: 1,maximumPairs: 32))
            let plain = try scene(baked), recessed = try scene(limited)
            XCTAssertEqual(plain.logicalResourceByteCount,recessed.logicalResourceByteCount)
            let grazing = try lamp(0.20,0.03)
            let control = try render(plain,grazing)
            let shaded = try render(recessed,grazing)
            XCTAssertGreaterThan(Int(control[centre])-Int(shaded[centre]),12)
            XCTAssertEqual(try render(recessed,lamp(0.20,0.03,spot: spot)),shaded)
            // Sweep across the horizon. At 200 mm a 1 mm rise is
            // less than a third of a degree. A binary cutoff would
            // create a large jump in this sequence.
            var sweep = [Int]()
            for mm in 5...75 {
                let source = try lamp(0.2,Double(mm)*0.001)
                let sample = try render(recessed,source)
                sweep.append(Int(sample[centre]))
            }
            let jumps = zip(sweep,sweep.dropFirst()).map { abs($1-$0) }
            XCTAssertGreaterThan(sweep.last! - sweep.first!,40)
            XCTAssertLessThanOrEqual(try XCTUnwrap(jumps.max()),10)
            XCTAssertEqual(try render(scene(off),grazing),control)
            XCTAssertEqual(try render(scene(rebaked),grazing),control)
            XCTAssertEqual(try render(plain,nil),try render(recessed,lamp(0.2,0.03,range: 0.14)))
            // The cover itself only has one code of occlusion. Even
            // its visible back face must retain the unobstructed result.
            XCTAssertEqual(try XCTUnwrap(baked.skinVisibility[other]?.samples.min()),254)
            let overhead = try lamp(0,0.2)
            XCTAssertEqual(try render(plain,overhead),try render(recessed,overhead))
            // The horizon belongs only to the local lights. Neither
            // sky nor the key should pay a second occlusion factor.
            XCTAssertEqual(try draw(plain,fieldOfView: 0.02,additionalPart: other),
                           try draw(recessed,fieldOfView: 0.02,additionalPart: other))
            XCTAssertNil(limited.bakingSkinVisibility(for: parts,radiusMetres: .nan,strength: 1,maximumPairs: 32))
            XCTAssertEqual(try render(recessed,grazing),shaded)
        }
    }

    func testFlatSkinTriangleCannotShadeItselfAfterTranslation() throws {
        let rig = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .face],
                                            trianglePolicy: .fineDetail))
        let source = try part()
        let material = source.mesh.materials[0]
        let slot = try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: material.handle))
        // At 10 µm a single Float ULP between a vertex and the average
        // Z coordinate can create a visible false cavity with smooth normals.
        for z: Float in [0, -1.53, 0.88, 1023.75] {
            let points: [SIMD3<Float>] = [[0,0,z], [0.00001,0,z], [0,0.00001,z]]
            let vertices = points.map { SceneMesh.Vertex(position: $0, normal: [0.6,0,0.8]) }
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,2],
                materials: [material], submeshes: [slot], trianglePolicy: .fineDetail))
            let skin = try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: mesh,
                                                  influences: Array(source.influences.prefix(3))))
            let result = try XCTUnwrap(rig.bakingSkinVisibility(for: [(id,skin)], radiusMetres: 0.04,
                                                                strength: 1, maximumPairs: 3))
            XCTAssertEqual(result.skinVisibility[id]?.samples, [255,255,255], "z = \(z)")
        }
    }

    func testSkinVisibilityPreservesMatchedSeamCopiesAndRejectsInvalidWorkLimits() throws {
        let twin = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let blocker = try XCTUnwrap(SceneRenderIdentifier(rawValue: 3))
        let rig = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .face, twin: .face, blocker: .face]))
        let skin = try part(tiny: true)
        let cover = try part(normal: [0,0,-1], atZ: 0.031)
        let parts = [(id,skin), (twin,skin), (blocker,cover)]
        let shaded = try XCTUnwrap(rig.bakingSkinVisibility(for: parts, radiusMetres: 0.075,
                                                            strength: 1, maximumPairs: 72))
        let left = try XCTUnwrap(shaded.skinVisibility[id]?.samples)
        let right = try XCTUnwrap(shaded.skinVisibility[twin]?.samples)
        XCTAssertEqual(left, right)
        XCTAssertTrue(left.allSatisfy { $0 < 255 })
        XCTAssertTrue(rig.skinVisibility.isEmpty)
        for cap in [Int.min, 0, 71, 128_000_001, Int.max] {
            XCTAssertNil(shaded.bakingSkinVisibility(for: parts, radiusMetres: 0.075, strength: 1, maximumPairs: cap))
        }
        XCTAssertEqual(shaded.skinVisibility[id]?.samples, left)
    }

    func testBacklightingUsesThicknessAndRetainsTheTextureBudget() throws {
        let original = try atlas()
        let part = try part()
        XCTAssertNil(PortraitRig.FaceAtlas(edge: 2,pigment: original.pigment,
            normalRoughness: original.normalRoughness,thicknessTenthsMM: [10,20]))
        func fitted(_ thickness: UInt8?) throws -> SceneSnapshotRenderer {
            let map = try XCTUnwrap(PortraitRig.FaceAtlas(edge: 2, pigment: original.pigment,
                normalRoughness: original.normalRoughness, thicknessTenthsMM: thickness.map { [$0] }))
            XCTAssertEqual(map.mipByteCount,original.mipByteCount)
            let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.face],atlas: map))
            return try make(part,fit)
        }
        let opaque = try fitted(nil)
        let missing = try fitted(0)
        let thin = try fitted(16)
        let thick = try fitted(80)
        XCTAssertEqual(opaque.logicalResourceByteCount,thin.logicalResourceByteCount)
        XCTAssertEqual(try draw(opaque),try draw(thin))
        let back = SIMD3<Float>(0,0,-1)
        func illuminated(_ renderer: SceneSnapshotRenderer) throws -> [UInt8] {
            try draw(renderer, intensity: 4, keyDirection: back)
        }
        let control = try illuminated(opaque)
        XCTAssertEqual(control, try illuminated(missing))
        let bright = try illuminated(thin), dim = try illuminated(thick)
        let red = (32*64+32)*4+2
        XCTAssertGreaterThan(Int(bright[red]),Int(dim[red])+8)
        XCTAssertGreaterThanOrEqual(dim[red],control[red])
        XCTAssertEqual(try draw(thin,intensity: 0,keyDirection: back),
                       try draw(opaque,intensity: 0,keyDirection: back))
    }

    func testInvalidAtlasAndIncompatibleFinishOrPolicyFailClosed() throws {
        let detail = try atlas().normalRoughness
        for edge in [Int.max, 4096, 3, 0] {
            XCTAssertNil(PortraitRig.FaceAtlas(edge: edge, pigment: [], normalRoughness: detail))
        }
        XCTAssertNil(PortraitRig.FaceAtlas(edge: 2, pigment: [0,0,0,0], normalRoughness: detail))
        let rig = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face]))
        let tiny = try part(tiny: true)
        XCTAssertThrowsError(try make(tiny, rig, eye: true))
        XCTAssertThrowsError(try make(tiny, rig))
        let admitted = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face], trianglePolicy: .fineDetail))
        let renderer = try make(tiny, admitted)
        XCTAssertNoThrow(try renderer.applyPortrait(.neutral))
    }

    func testPortraitStagingCoversAtlasAndNestedSkinUpload() throws {
        let part = try part()
        let detail = try atlas(alpha: 160)
        let rig = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face], atlas: detail))
        try checkPortraitStaging(part, rig: rig, textures: 3, expectedMapBytes: 24)

        let relief = try XCTUnwrap(PortraitRig.FaceAtlas(edge: 2, pigment: detail.pigment,
            normalRoughness: detail.normalRoughness, thicknessTenthsMM: [10]))
        let drive = PoseCorrectives.Driver.expression(channel: .smile, peak: 1, radius: 1)
        let pressure = try correction(part, [.init(id: 9, drivers: [drive], geometryStrength: 0, wrinkleStrength: 1)])
        let layered = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face], atlas: relief,
            correctives: [id:pressure], creases: try crease([9])))
        // Thickness shares the packed normal texture. The 2x2 crease adds 16 + 4 bytes.
        XCTAssertThrowsError(try make(part, layered, textures: 3)) { error in
            XCTAssertEqual(error as? SceneSnapshotRendererError, .tooManyTextures(actual: 4, limit: 3))
        }
        try checkPortraitStaging(part, rig: layered, textures: 4, expectedMapBytes: 44)
    }

    private func checkPortraitStaging(_ part: SkinBinding, rig: PortraitRig, textures: Int,
                                      expectedMapBytes: Int) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let expected = try make(part, rig, textures: textures)
        let resident = expected.logicalResourceByteCount
        // All authored maps and two tables are reserved across the skin's immutable upload.
        let outer = expectedMapBytes + 256 * (8 + 8)
        let totalScratch = outer + 4 * (48 + 16 + 8 + 16)
        let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 1, maximumInstances: 1,
            maximumResourceBytes: resident, maximumTextures: textures, maximumDrawCalls: 1))
        func makeLedger(_ limit: Int) throws -> ResourceResidencyBudget {
            ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
                maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: limit,
                maximumResidentEstimatedBytes: resident, maximumInFlightRetirementEstimatedBytes: 0,
                maximumTotalEstimatedBytes: resident + totalScratch,
                maximumTotalLogicalBytes: resident + totalScratch, maximumLiveLeaseCount: 4)))
        }
        func load(_ ledger: ResourceResidencyBudget) throws -> SceneSnapshotRenderer {
            try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, staticMeshes: [],
                parts: [(id, part)], portrait: [id: .complexion(profile)], rig: rig,
                budget: budget.chargingUploadStaging(), sharedBudget: ledger)
        }
        for limit in [outer - 1, totalScratch - 1] {
            let denied = try makeLedger(limit)
            XCTAssertThrowsError(try load(denied)) { error in
                XCTAssertEqual(error as? ResourceResidencyBudgetError, .phaseBudgetExceeded(
                    phase: .staging, requiredEstimatedByteCount: limit + 1, limit: limit))
            }
            XCTAssertEqual(denied.snapshot.liveLeaseCount, 0)
            XCTAssertEqual(denied.snapshot.currentEstimatedByteCount, 0)
            XCTAssertEqual(denied.snapshot.staging.peakEstimatedByteCount, limit < outer ? 0 : outer)
        }
        let exact = try makeLedger(totalScratch)
        let renderer = try load(exact)
        XCTAssertEqual(exact.snapshot.staging.peakEstimatedByteCount, totalScratch)
        XCTAssertEqual(exact.snapshot.staging.estimatedByteCount, 0)
        XCTAssertEqual(exact.snapshot.currentEstimatedByteCount, resident)
        XCTAssertEqual(try draw(renderer), try draw(expected))
    }

    func testAtlasReservationsBusyFallbackAbandonAndRecovery() throws {
        let skin = try part()
        let detail = try atlas()
        XCTAssertEqual(detail.mipByteCount, 24)
        let rig = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face], atlas: detail))
        let legacy = try make(skin,nil)
        let required = legacy.logicalResourceByteCount + detail.mipByteCount
        XCTAssertThrowsError(try make(skin, rig, bytes: required-1))
        XCTAssertThrowsError(try make(skin, rig, textures: 2))
        let renderer = try make(skin, rig, bytes: required)
        XCTAssertEqual(renderer.logicalResourceByteCount, required)
        _ = try draw(renderer, abandon: true)
        try renderer.applyPortrait(.neutral)
        let pixels = try draw(renderer)
        XCTAssertNotEqual(pixels, try draw(legacy))
        try renderer.applyPortrait(.neutral)
        XCTAssertEqual(pixels, try draw(renderer))
        let empty = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face], atlas: atlas(alpha: 0)))
        let fallback = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face]))
        XCTAssertEqual(try draw(make(skin,empty)), try draw(make(skin,fallback)))
    }

    func testCornealReturnFollowsTheKeyAndDisappearsBehindABlocker() throws {
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.globe]))
        let renderer = try make(part(eye: true),fit,eye: true)
        let blocker = try XCTUnwrap(SceneSunBlocker(minimum: WorldPosition(meters: [-1,-1,0.064])!,
                                                    maximum: WorldPosition(meters: [1,1,0.082])!))
        let dark = try draw(renderer,eye: true,intensity: 0)
        func highlightCenter(_ x: Float) throws -> Float {
            let direction = SIMD3<Float>(x,0,1)
            let bright = try draw(renderer,eye: true,keyDirection: direction)
            let shade = try draw(renderer,eye: true,keyDirection: direction,blocker: blocker,expectLight: false)
            XCTAssertTrue(shade == dark)
            // In this planar patch the reflected X component increases
            // with pixel X. Track high-energy pixels, not the brown iris.
            let pixels = (0..<(64*64)).filter { bright[4*$0+1] > 175 }
            XCTAssertGreaterThan(pixels.count,16)
            return Float(pixels.reduce(0) { $0 + ($1%64) }) / Float(max(1,pixels.count))
        }
        let left = try highlightCenter(-0.105)
        let right = try highlightCenter(0.105)
        XCTAssertGreaterThan(right-left,4)
        XCTAssertEqual(try highlightCenter(-0.105),left)
    }

    func testNearZenithKeyDoesNotFlipTheCornealReflection() throws {
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.globe]))
        let reflection = simd_normalize(SIMD3<Float>(0.08,0.9868,0.1406))
        let n = simd_normalize(reflection + [0,0,1])
        let renderer = try make(part(eye: true,normal: n),fit,eye: true)
        func light(_ h: Float) throws -> [UInt8] {
            try draw(renderer,eye: true,intensity: 1,keyDirection: [0,h,sqrt(1-h*h)])
        }
        let a = try light(0.98999), b = try light(0.99001)
        XCTAssertGreaterThan(a[(32*64+32)*4+1],48)
        let delta = zip(a,b).map { abs(Int($0)-Int($1)) }
        XCTAssertLessThanOrEqual(try XCTUnwrap(delta.max()),2)
    }

    func testIrisDepthIsAReversibleFitInNeutralMetres() throws {
        let radius = anatomy.irisRadius
        let face = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face]))
        XCTAssertNil(face.fittingIris(apexDepthMetres: 0.5*radius))
        let binding = try part(eye: true)
        for region: PortraitRig.Region in [.globe,.iris] {
            let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:region]))
            let fitted = try XCTUnwrap(fit.fittingIris(apexDepthMetres: 0.65*radius))
            XCTAssertNotNil(fitted.fittingIris(apexDepthMetres: 0.45*radius))
            let stock = try make(binding,fit,eye: true)
            let renderer = try make(binding,fitted,eye: true)
            let original = try draw(renderer,eye: true)
            for value: Float in [0, -radius, (0.45*radius).nextDown, (0.65*radius).nextUp, .nan, .infinity] {
                XCTAssertNil(fitted.fittingIris(apexDepthMetres: value))
            }
            XCTAssertEqual(try draw(renderer,eye: true),original)
            XCTAssertEqual(renderer.logicalResourceByteCount,stock.logicalResourceByteCount)
            let removed = try XCTUnwrap(fitted.fittingIris(apexDepthMetres: nil))
            XCTAssertEqual(try draw(make(binding,removed,eye: true),eye: true),try draw(stock,eye: true))
            XCTAssertNotEqual(original,try draw(stock,eye: true))
        }
    }

    func testIrisLightReachesAcrossThePupilAndRespectsBothShadowPaths() throws {
        let base = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.globe]))
        let fit = try XCTUnwrap(base.fittingIris(apexDepthMetres: 0.64*anatomy.irisRadius))
        let blocker = try XCTUnwrap(SceneSunBlocker(minimum: WorldPosition(meters: [-1,-1,0.064])!,
                                                    maximum: WorldPosition(meters: [1,1,0.082])!))
        // At 55 degrees the external glint misses this flat patch.
        // A bundle entering the cap concentrates on the far side of
        // the pupil. Compare each texel to itself with the key reversed.
        func value(_ bytes: [UInt8], _ x: Int) -> Double {
            var sum = 0
            for row in 29...34 {
                for column in (x-1)...(x+1) {
                    sum += Int(bytes[4*(64*row+column)+2])
                }
            }
            return Double(sum)/18
        }
        for shadow in [false,true] {
            let renderer = try make(part(eye: true),fit,eye: true,bytes: 8<<20,textures: 4,shadow: shadow)
            let left = SIMD3<Float>(-0.819,0,0.574)
            let right = SIMD3<Float>(0.819,0,0.574)
            let a = try draw(renderer,eye: true,keyDirection: left,shadow: shadow)
            let b = try draw(renderer,eye: true,keyDirection: right,shadow: shadow)
            XCTAssertGreaterThan(value(a,45)-value(b,45),7)
            XCTAssertGreaterThan(value(b,18)-value(a,18),7)
            let dark = try draw(renderer,eye: true,intensity: 0,shadow: shadow)
            XCTAssertEqual(try draw(renderer,eye: true,keyDirection: left,blocker: blocker,
                                    shadow: shadow,expectLight: false),dark)
            let wide = try XCTUnwrap(PortraitExpression(sample: PortraitExpression.neutral.sample,pupil: 1))
            try renderer.applyPortrait(wide)
            XCTAssertNotEqual(a,try draw(renderer,eye: true,keyDirection: left,shadow: shadow))
            try renderer.applyPortrait(.neutral)
            XCTAssertEqual(a,try draw(renderer,eye: true,keyDirection: left,shadow: shadow))
        }
    }

    func testIrisFollowsAMirroredHeadAndPreservesTheKeyReflection() throws {
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.iris])?
            .fittingIris(apexDepthMetres: 0.0031))
        let renderer = try make(part(eye: true),fit,eye: true)
        let key = SIMD3<Float>(0.8,0.12,0.60)
        let a = try draw(renderer,eye: true,keyDirection: key)
        let b = try draw(renderer,eye: true,keyDirection: [-key.x,key.y,key.z],mirrorX: true)
        var diff = 0
        for y in 18...45 {
            for x in 16...47 {
                let j = 4*(64*y+x)
                let k = 4*(64*y+63-x)
                diff = max(diff,abs(Int(a[j+2])-Int(b[k+2])))
            }
        }
        XCTAssertLessThanOrEqual(diff,2)
        func meanX(_ k: Float) throws -> Double {
            let pixels = try draw(renderer,eye: true,keyDirection: [k,0,1])
            let glints = (0..<4096).filter { pixels[4*$0+1] > 175 }
            XCTAssertGreaterThan(glints.count,16)
            return Double(glints.reduce(0) { $0 + $1%64 }) / Double(max(1,glints.count))
        }
        let left = try meanX(-0.105)
        let right = try meanX(0.105)
        XCTAssertGreaterThan(right-left,4)
    }

    func testIrisCannotCollectKeyLightThroughTheBackOfTheGlobe() throws {
        let base = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.globe]))
        let fit = try XCTUnwrap(base.fittingIris(apexDepthMetres: 0.0031))
        let patch = try part(eye: true, normal: [0,0,-1], reverse: true, eyeZ: -0.012)
        let pose = try XCTUnwrap(skeleton.pose(localTransforms: [.init(rotationXYZW: [1,0,0,0])!]))
        // View a posterior patch in isolation. A key on the other side
        // must not project the anterior caustic through the eyeball.
        func rear(_ rig: PortraitRig) throws -> [UInt8] {
            let renderer = try make(patch,rig,eye: true)
            return try draw(renderer,eye: true,pose: pose,keyDirection: [0,0,-1],expectLight: false)
        }
        let first = try rear(base), second = try rear(fit)
        let delta = zip(first,second).map { abs(Int($0) - Int($1)) }
        XCTAssertLessThanOrEqual(try XCTUnwrap(delta.max()),1)
    }

    func testIrisCentreRemainsDarkAcrossSubmicronPixelFootprints() throws {
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.globe])?
            .fittingIris(apexDepthMetres: 0.0031))
        let renderer = try make(part(eye: true),fit,eye: true)
        // The axes of this flat surface are constant. Zooming through
        // one micrometre per pixel must keep both views inside the pupil.
        func centre(_ fov: Float) throws -> Int {
            let pixels = try draw(renderer,eye: true,fieldOfView: fov,
                                  keyDirection: [0.819,0,0.574],expectLight: false)
            return Int(pixels[4*(64*32+32)+2])
        }
        let a = try centre(0.00048), b = try centre(0.00062)
        XCTAssertLessThanOrEqual(abs(a-b),2)
    }

    func testIrisTransitionHonoursPartialSceneVisibility() throws {
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.globe])?
            .fittingIris(apexDepthMetres: 0.0031))
        let renderer = try make(part(eye: true),fit,eye: true)
        // At normal incidence the 4 mm receiver bias leaves 3 m to
        // the slab. A path of half (8 mm + 0.006 * 3000 mm) covers half
        // the key. Black sky isolates the direct term from sky occlusion.
        let slab = try XCTUnwrap(SceneSunBlocker(minimum: WorldPosition(meters: [-1,-1,3.016])!,
                                                 maximum: WorldPosition(meters: [1,1,3.029])!))
        let sky = try blackSky()
        let blocked = try draw(renderer,eye: true,atmosphere: sky,intensity: 1.6,
                               fieldOfView: 0.377,keyDirection: [0,0,1],blocker: slab)
        let half = try draw(renderer,eye: true,atmosphere: sky,intensity: 0.8,
                            fieldOfView: 0.377,keyDirection: [0,0,1])
        var diff = 0, peak = 0
        // Below the pupil, clear of the upper lid, with a footprint
        // broad enough to mix the opaque and refracted responses.
        for y in 36...37 {
            for x in 27...36 {
                let i = 4*(64*y+x)+2
                peak = max(peak,Int(half[i]))
                diff = max(diff,abs(Int(blocked[i])-Int(half[i])))
            }
        }
        XCTAssertGreaterThan(peak,12)
        XCTAssertLessThanOrEqual(diff,2)
    }

    func testPupilRespondsAndResetsOnTheSameEyeSurface() throws {
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.globe]))
        let renderer = try make(part(eye: true), fit, eye: true)
        let neutral = try draw(renderer, eye: true)
        let large = try XCTUnwrap(PortraitExpression(sample: PortraitExpression.neutral.sample, pupil: 1))
        try renderer.applyPortrait(large)
        let wide = try draw(renderer, eye: true)
        XCTAssertGreaterThan(zip(neutral,wide).filter { $0 > $1 }.count, 64)
        try renderer.applyPortrait(.neutral)
        XCTAssertEqual(neutral, try draw(renderer, eye: true))
    }
}

extension PortraitRigTests {
    func testWeatherAndBodyCorrectionsRecoverAsOneTransaction() throws {
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.exposedSkin]))
        let renderer = try make(part(),fit)
        let dry = try draw(renderer)
        var wet = CharacterSurfaceState()
        let rain = try XCTUnwrap(WeatherConsequenceState(rainIntensity: 1, fogDensity: 0,
                                                          windSpeedMPS: 1, puddleWetness: 0.9))
        for _ in 0..<50 {
            XCTAssertTrue(wet.advance(weather: rain, shelter: 0, exertion: 0.5, soilContact: 0.2, seconds: 0.1))
        }
        try renderer.applyPortrait(.neutral,condition: wet)
        let damp = try draw(renderer)
        XCTAssertNotEqual(dry,damp)
        let shift = try XCTUnwrap(SkinContour.Control(center: [0,0.036,0.018], radii: .init(repeating: 0.1),
                                                      offset: [0.013,0,0]))
        let adjust = try XCTUnwrap(SkinContour(controls: [shift]))
        try renderer.applyPortrait(.neutral,condition: wet,contours: [id:adjust])
        let adjusted = try draw(renderer)
        XCTAssertNotEqual(damp,adjusted)
        let invalid = try XCTUnwrap(SceneRenderIdentifier(rawValue: 99))
        XCTAssertThrowsError(try renderer.applyPortrait(.neutral,contours: [invalid:adjust]))
        XCTAssertEqual(try draw(renderer),adjusted)
        // Move just the first corner through its neighbour. The local
        // Jacobians at all four vertices remain positive.
        let step = try XCTUnwrap(SkinContour.Control(center: [-0.022,0.014,0.018],
                                                     radii: .init(repeating: 0.04), offset: [0.018,0,0]))
        let fold = try XCTUnwrap(SkinContour(controls: [step,step,step]))
        XCTAssertThrowsError(try renderer.applyPortrait(.neutral,contours: [id:fold]))
        XCTAssertEqual(try draw(renderer),adjusted)
        try renderer.applyPortrait(.neutral)
        XCTAssertEqual(try draw(renderer),dry)
        let face = try make(part(), PortraitRig(anatomy: anatomy,regions: [id:.face]))
        XCTAssertThrowsError(try face.applyPortrait(.neutral,contours: [id:adjust]))
    }
}

extension PortraitRigTests {
    func testAssociatedMipChainDoesNotBorrowInvisiblePigment() throws {
        let red: [UInt8] = [255,0,0,255]
        let mixed = try XCTUnwrap(PortraitRig.FaceAtlas(edge: 2, pigment: red+red+red+[0,255,0,0],
                                                        normalRoughness: atlas().normalRoughness))
        let levels = try XCTUnwrap(MaterialMipChain.makePortrait(mixed))
        XCTAssertEqual(levels.count,2)
        XCTAssertEqual(Array(levels[0].rgba.suffix(4)),[0,0,0,0])
        XCTAssertEqual(levels[1].rgba,[225,0,0,191])
    }

    func testShelterPrecedesGlobalWetnessAndFogFollowsDarkFibers() throws {
        let skin = try part(normal: [0,0.8,0.6])
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.exposedSkin]))
        let renderer = try make(skin,fit)
        let storm = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 1))
        let dry = try draw(renderer,atmosphere: .neutral)
        XCTAssertEqual(try draw(renderer,atmosphere: storm),dry)
        let unbound = try make(skin,nil)
        XCTAssertNotEqual(try draw(unbound,atmosphere: storm),try draw(unbound,atmosphere: .neutral))

        let hair = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.hair]))
        let groom = try SceneSnapshotRenderer(device: renderer.device,color: .bgra8Unorm_srgb,
            staticMeshes: [], parts: [(id,skin)], portrait: [id:.fiber],rig: hair,budget: .standard)
        func black(_ extinction: Float) throws -> SceneAtmosphere {
            try XCTUnwrap(.init(linearHazeColor: .one, extinctionPerMeter: extinction, wetness: 0,
                                reflectsWetSurfaces: false,usesHazeBackground: false,usesWetnessMask: false,
                                skylight: .init(zenith: .zero,ground: .zero)))
        }
        let center = 4*(64*32+32)
        let dark = try draw(groom,atmosphere: black(0),intensity: 0)
        let fog = try draw(groom,atmosphere: black(1),intensity: 0)
        let expected = 255*(1.055*pow(1-exp(-0.222),1/2.4)-0.055)
        for channel in center..<(center+3) {
            XCTAssertEqual(dark[channel],0)
            XCTAssertEqual(Double(fog[channel]),expected,accuracy: 1.0)
        }
    }
}

extension PortraitRigTests {
    func testFrontAndBackOfTheSameFiberReceiveTheSameKeyShadow() throws {
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.garment]))
        let rain = try XCTUnwrap(WeatherConsequenceState(rainIntensity: 1, fogDensity: 0,
                                                          windSpeedMPS: 1, puddleWetness: 1))
        var damp = CharacterSurfaceState()
        for _ in 0..<40 {
            XCTAssertTrue(damp.advance(weather: rain,shelter: 0,exertion: 0,soilContact: 0,seconds: 0.1))
        }
        XCTAssertGreaterThan(damp.fabric,0.5)
        func card(_ sign: Float) throws -> [UInt8] {
            let surface = try make(part(normal: [0,0,sign]),fit,bytes: 8<<20,shadow: true)
            try surface.applyPortrait(.neutral,condition: damp)
            return try draw(surface,keyDirection: [0,0,1],shadow: true)
        }
        let a = try card(1), b = try card(-1)
        let center = (32*64+32)*4+2
        XCTAssertEqual(Double(a[center]),Double(b[center]),accuracy: 1)
    }

    func testBlockingTheKeyAlsoRemovesFilmSheenAndTransmission() throws {
        func cover(_ z: Double) throws -> SceneSunBlocker {
            try XCTUnwrap(.init(minimum: WorldPosition(meters: [-1,-1,z])!,
                                maximum: WorldPosition(meters: [1,1,z+0.02])!))
        }
        let map = try atlas()
        let thin = try XCTUnwrap(PortraitRig.FaceAtlas(edge: 2,pigment: map.pigment,
            normalRoughness: map.normalRoughness,thicknessTenthsMM: [10]))
        for region: PortraitRig.Region in [.globe,.hair,.face] {
            let eye = region == .globe
            let skin = region == .face
            let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:region],atlas: skin ? thin : nil))
            let blocker = try cover(skin ? -0.14 : 0.065)
            let direction = SIMD3<Float>(0,0,skin ? -1 : 1)
            for shadow in [false,true] {
                let renderer = try make(part(eye: eye),fit,eye: eye,bytes: 8<<20,textures: 4,shadow: shadow)
                let lit = try draw(renderer,eye: eye,keyDirection: direction,shadow: shadow)
                let dim = try draw(renderer,eye: eye,keyDirection: direction,blocker: blocker,
                                   shadow: shadow,expectLight: false)
                let dark = try draw(renderer,eye: eye,intensity: 0,keyDirection: direction,shadow: shadow)
                let center = (32*64+32)*4+2
                XCTAssertGreaterThan(lit[center],dim[center],"\(region), shadow \(shadow)")
                XCTAssertEqual(dim[center],dark[center],"\(region), shadow \(shadow)")
            }
        }
        let black = try part(tint: .zero)
        let binding = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.face],atlas: thin))
        let plain = try XCTUnwrap(PortraitRig(anatomy: anatomy,regions: [id:.face],atlas: map))
        let a = try draw(make(black,binding),keyDirection: [0,0,-1],expectLight: false)
        let b = try draw(make(black,plain),keyDirection: [0,0,-1],expectLight: false)
        let center = (32*64+32)*4+2
        XCTAssertEqual(a[center],b[center])
    }
}

extension PortraitRigTests {
    private func acting(smile: Float = 0, brow: Float = 0) throws -> PortraitExpression {
        let take = try XCTUnwrap(FacialPerformance(expressions: [.init(tick: 0, smile: smile, brow: brow)],
                                                   visemes: [], maximumKeys: 1))
        return try XCTUnwrap(PortraitExpression(sample: XCTUnwrap(take.sample(at: 0))))
    }

    private func correction(_ binding: SkinBinding, _ targets: [PoseCorrectives.Target]) throws -> PoseCorrectives {
        try XCTUnwrap(PoseCorrectives(skin: binding, targets: targets, maximumTargets: 32,
                                      maximumDeltaEntries: 32_768, maximumPositionDeltaMetres: 0.1))
    }

    private func crease(_ ids: [UInt32], pixel: [UInt8] = [255,0,0,0]) throws -> PortraitRig.FaceCreases {
        let masks = try XCTUnwrap(SceneMesh.LinearTexture(width: 2, height: 2, rgba: pixel+pixel+pixel+pixel))
        return try XCTUnwrap(.init(masks: masks, targetIDs: ids))
    }

    func testCreaseChannelsUseAuthoredIDsAndReleaseOnCutFadeAndLegacyFallback() throws {
        let skin = try part()
        let drivers: [PoseCorrectives.Driver] = [
            .expression(channel: .smile, peak: 1, radius: 1),
            .expression(channel: .brow, peak: -1, radius: 1),
            .expression(channel: .blink, peak: 1, radius: 1),
            .expression(channel: .jaw, peak: 1, radius: 1)
        ]
        let targets = drivers.enumerated().map { i, driver in
            PoseCorrectives.Target(id: UInt32(i+1), drivers: [driver], geometryStrength: 0, wrinkleStrength: 1)
        }
        let program = try correction(skin,targets)
        let chart = try crease([4,2,3,1],pixel: [0,0,0,255])
        let rig = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face],
                                           correctives: [id:program], creases: chart))
        let plain = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face]))
        for shadow in [false,true] {
            let count = shadow ? 2 : 1
            let base = try make(skin,plain,bytes: 2<<20,textures: count,shadow: shadow)
            let bytes = base.logicalResourceByteCount + 20
            XCTAssertEqual(chart.mipByteCount,20)
            XCTAssertThrowsError(try make(skin,rig,bytes: bytes-1,shadow: shadow))
            XCTAssertThrowsError(try make(skin,rig,bytes: bytes,textures: count,shadow: shadow))
            let renderer = try make(skin,rig,bytes: bytes,textures: count+1,shadow: shadow)
            XCTAssertEqual(renderer.logicalResourceByteCount,bytes)
            let rest = try draw(renderer,shadow: shadow)
            let peak = try acting(smile: 1)
            try base.applyPortrait(peak)
            let off = try draw(base,shadow: shadow)
            func total(_ p: [UInt8]) -> Int { p.reduce(0) { $0 + Int($1) } }
            try renderer.applyPortrait(peak,skeletonPose: skeleton.restPose)
            let active = try draw(renderer,shadow: shadow)
            XCTAssertLessThan(total(active),total(off)-200)
            try renderer.applyPortrait(peak,skeletonPose: skeleton.restPose,detailWeight: 0.5)
            let mid = try draw(renderer,shadow: shadow)
            XCTAssertLessThan(total(active),total(mid))
            XCTAssertLessThan(total(mid),total(off))
            try renderer.applyPortrait(peak,skeletonPose: skeleton.restPose,detailWeight: 0)
            XCTAssertEqual(try draw(renderer,shadow: shadow),off)
            try renderer.applyPortrait(peak,skeletonPose: skeleton.restPose)
            _ = try draw(renderer,abandon: true,shadow: shadow)
            XCTAssertEqual(try draw(renderer,shadow: shadow),active)
            let switchPose = try acting(brow: -1)
            try renderer.applyPortrait(switchPose,skeletonPose: skeleton.restPose)
            try base.applyPortrait(switchPose)
            XCTAssertEqual(try draw(renderer,shadow: shadow),try draw(base,shadow: shadow))
            try renderer.applyPortrait(peak,skeletonPose: skeleton.restPose)
            try renderer.applyPortrait(peak)
            XCTAssertEqual(try draw(renderer,shadow: shadow),off)
            try renderer.applyPortrait(.neutral,skeletonPose: skeleton.restPose)
            XCTAssertEqual(try draw(renderer,shadow: shadow),rest)
        }
    }

    func testBodyOffsetsCannotBeRenderedWithAnotherPoseAndResetAfterRejection() throws {
        let binding = try part()
        let turn = try XCTUnwrap(Skeleton.Transform(rotationXYZW: [0,0,sin(0.1),cos(0.1)]))
        let pose = try XCTUnwrap(skeleton.pose(localTransforms: [turn]))
        let target = PoseCorrectives.Target(id: 42, drivers: [
            .rotation(jointID: 0, peakLocalXYZW: turn.rotationXYZW, radiusRadians: 0.15)
        ], deltas: [.init(vertexIndex: 2, position: [0.009,0,0])])
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.exposedSkin],
            deformation: .rigidDualQuaternion, correctives: [id:correction(binding,[target])]))
        let renderer = try make(binding,fit)
        let original = try draw(renderer)
        let off = try draw(renderer,pose: pose)
        try renderer.applyPortrait(.neutral,skeletonPose: pose)
        let result = try draw(renderer,pose: pose)
        XCTAssertNotEqual(result,off)
        XCTAssertThrowsError(try draw(renderer))
        let stranger = try XCTUnwrap(Skeleton(id: 124, joints: skeleton.joints, maximumJoints: 1))
        let scale = try XCTUnwrap(skeleton.pose(localTransforms: [.init(scale: [2,1,1])!]))
        let far = try XCTUnwrap(skeleton.pose(localTransforms: [.init(translation: [1080,0,0])!]))
        for bad in [scale,far,stranger.restPose] {
            XCTAssertThrowsError(try renderer.applyPortrait(.neutral,skeletonPose: bad))
        }
        for value: Float in [-0.01,1.01,.nan,.infinity] {
            XCTAssertThrowsError(try renderer.applyPortrait(.neutral,skeletonPose: pose,detailWeight: value))
        }
        XCTAssertEqual(try draw(renderer,pose: pose),result)
        try renderer.applyPortrait(.neutral,skeletonPose: skeleton.restPose)
        XCTAssertEqual(try draw(renderer),original)
        try renderer.applyPortrait(.neutral,skeletonPose: pose)
        try renderer.applyPortrait(.neutral)
        XCTAssertEqual(try draw(renderer,pose: pose),off)
        XCTAssertEqual(try draw(renderer),original)
    }
}

extension PortraitRigTests {
    func testCorrectiveAdmissionChecksThePartitionAndWholeActorBudget() throws {
        let a = try part()
        let b = try part(tint: [0.5,1,1])
        let second = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let drive = PoseCorrectives.Driver.expression(channel: .smile, peak: 1, radius: 1)
        let pressure = try correction(a,[.init(id: 9, drivers: [drive], geometryStrength: 0, wrinkleStrength: 1)])
        let chart = try crease([9])
        for ids: [UInt32] in [[],[9,9],[1,2,3,4,5]] {
            XCTAssertNil(PortraitRig.FaceCreases(masks: chart.masks, targetIDs: ids))
        }
        for region: PortraitRig.Region in [.globe,.iris,.upperTeeth,.hair,.eyelashes,.garment,.exposedSkin] {
            XCTAssertNil(PortraitRig(anatomy: anatomy, regions: [id:region], correctives: [id:pressure], creases: chart))
        }
        XCTAssertNil(PortraitRig(anatomy: anatomy, regions: [id:.face], correctives: [second:pressure], creases: chart))
        XCTAssertNil(PortraitRig(anatomy: anatomy, regions: [id:.face], correctives: [id:pressure]))
        XCTAssertNil(PortraitRig(anatomy: anatomy, regions: [id:.face], correctives: [id:pressure],
                                 creases: try crease([9,11])))
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face],
                                           correctives: [id:pressure], creases: chart))
        XCTAssertThrowsError(try make(b,fit)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError,.invalidPose)
        }
        let changed = try XCTUnwrap(Skeleton(id: skeleton.id, joints: [
            .init(id: 7, parentIndex: nil, restLocal: .init()!)
        ], maximumJoints: 1))
        let foreign = try XCTUnwrap(SkinBinding(skeleton: changed, mesh: a.mesh, influences: a.influences))
        XCTAssertThrowsError(try make(foreign,fit))
        let tooFar = try correction(a, [.init(id: 4, drivers: [drive],
            deltas: [.init(vertexIndex: 0, position: [0,0,0.0251])])])
        XCTAssertNil(PortraitRig(anatomy: anatomy, regions: [id:.exposedSkin], correctives: [id:tooFar]))
        let shapes = try correction(a,(0..<32).map { k in
            .init(id: UInt32(k), drivers: [drive], deltas: [.init(vertexIndex: 0, position: [0,0,0.0001])])
        })
        XCTAssertNotNil(PortraitRig(anatomy: anatomy, regions: [id:.exposedSkin], correctives: [id:shapes]))
        XCTAssertNil(PortraitRig(anatomy: anatomy, regions: [id:.garment,second:.face],
                                 correctives: [id:shapes,second:pressure], creases: chart))
        XCTAssertNoThrow(try make(a,fit))
    }

    func testFineFaceRejectsFoldWithoutLosingThePreviousTension() throws {
        let skin = try part(tiny: true)
        let target = PoseCorrectives.Target(id: 2, drivers: [.expression(channel: .smile, peak: 1, radius: 1)],
            deltas: [.init(vertexIndex: 2, position: [-0.002,0,0])], wrinkleStrength: 1)
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face], trianglePolicy: .fineDetail,
            correctives: [id:correction(skin,[target])], creases: crease([2])))
        let renderer = try make(skin,fit)
        let expression = try acting(smile: 1)
        try renderer.applyPortrait(expression)
        let plain = try draw(renderer,fieldOfView: 0.035)
        try renderer.applyPortrait(expression,skeletonPose: skeleton.restPose,detailWeight: 0.1)
        let before = try draw(renderer,fieldOfView: 0.035)
        XCTAssertGreaterThan(zip(before,plain).filter { $0 != $1 }.count, 16)
        XCTAssertThrowsError(try renderer.applyPortrait(expression,skeletonPose: skeleton.restPose))
        XCTAssertEqual(try draw(renderer,fieldOfView: 0.035),before)
        try renderer.applyPortrait(expression)
        XCTAssertEqual(try draw(renderer,fieldOfView: 0.035),plain)
    }
}

extension PortraitRigTests {
    func testEditablePartitionsRequireARestMeshThatCanBeRestoredUnderTheRigPolicy() throws {
        let small = try part(tiny: true)
        let target = PoseCorrectives.Target(id: 19, drivers: [.expression(channel: .smile, peak: 1, radius: 1)],
            deltas: [.init(vertexIndex: 2, position: [0.015,0.015,0])])
        let model = try correction(small,[target])
        let pose = try XCTUnwrap(skeleton.pose(localTransforms: [.init(translation: [0.0001,0,0])!]))
        for region: PortraitRig.Region in [.exposedSkin,.garment] {
            let strict = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:region],
                                                  correctives: [id:model]))
            XCTAssertThrowsError(try make(small,strict)) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError,.invalidPose)
            }
            let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:region],
                trianglePolicy: .fineDetail, correctives: [id:model]))
            let renderer = try make(small,fit)
            let original = try draw(renderer,fieldOfView: 0.035)
            let expression = try acting(smile: 1)
            try renderer.applyPortrait(expression,skeletonPose: skeleton.restPose)
            XCTAssertNotEqual(try draw(renderer,fieldOfView: 0.035),original)
            try renderer.applyPortrait(expression,skeletonPose: skeleton.restPose,detailWeight: 0)
            XCTAssertEqual(try draw(renderer,fieldOfView: 0.035),original)
            try renderer.applyPortrait(expression,skeletonPose: skeleton.restPose)
            try renderer.applyPortrait(.neutral)
            XCTAssertEqual(try draw(renderer,fieldOfView: 0.035),original)
            XCTAssertNotEqual(try draw(renderer,fieldOfView: 0.035,pose: pose),original)
        }
    }
}

extension PortraitRigTests {
    func testRejectedGarmentLeavesBothGeometryAndFaceMaskIntact() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let cloth = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let skin = try part()
        let panel = skin.mesh.vertices.map { point in
            SceneMesh.Vertex(position: [0.018,0.036,0.027] + SIMD3(2*point.uv-1,0)*0.007,
                             normal: point.normal, uv: point.uv)
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: panel, indices: skin.mesh.indices,
                                         materials: skin.mesh.materials, submeshes: skin.mesh.submeshes))
        let sleeve = try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: mesh, influences: skin.influences))
        let up = PoseCorrectives.Driver.expression(channel: .smile, peak: 1, radius: 1)
        let down = PoseCorrectives.Driver.expression(channel: .brow, peak: -1, radius: 1)
        let relief = try correction(skin,[.init(id: 1, drivers: [up], geometryStrength: 0, wrinkleStrength: 1)])
        let lift = try correction(sleeve,[
            .init(id: 2, drivers: [up], deltas: [.init(vertexIndex: 2, position: [0,0.005,0])]),
            .init(id: 3, drivers: [down], deltas: [.init(vertexIndex: 2, position: [-0.018,0,0])])
        ])
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face,cloth:.garment],
            correctives: [id:relief,cloth:lift], creases: crease([1])))
        let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 2, maximumInstances: 2,
            maximumResourceBytes: 1<<20, maximumTextures: 3, maximumDrawCalls: 2))
        let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, staticMeshes: [],
            parts: [(id,skin),(cloth,sleeve)], portrait: [id:.complexion(profile),cloth:.fiber], rig: fit, budget: budget)
        let peak = try acting(smile: 1)
        try renderer.applyPortrait(peak)
        let off = try draw(renderer,additionalPart: cloth)
        try renderer.applyPortrait(peak,skeletonPose: skeleton.restPose)
        let before = try draw(renderer,additionalPart: cloth)
        // The left side only sees the face. The far right extends beyond the face.
        for columns in [0..<32,58..<64] {
            let changed = off.indices.filter { columns.contains(($0/4)%64) && off[$0] != before[$0] }
            XCTAssertGreaterThan(changed.count,3)
        }
        XCTAssertThrowsError(try renderer.applyPortrait(acting(brow: -1),skeletonPose: skeleton.restPose))
        XCTAssertEqual(try draw(renderer,additionalPart: cloth),before)
        try renderer.applyPortrait(peak)
        XCTAssertEqual(try draw(renderer,additionalPart: cloth),off)
    }
}

extension PortraitRigTests {
    private func comb(_ skin: SkinBinding, kind: PortraitGroom.Surface = .scalp,
                      horizontal: Bool = false, flat: Bool = false) throws -> PortraitGroom {
        let samples = try skin.mesh.vertices.map { vertex in
            let p = vertex.position
            return try XCTUnwrap(PortraitGroom.Sample(surface: kind,
                acrossMetres: flat ? 0 : (horizontal ? p.y : p.x),
                alongMetres: horizontal ? p.x : p.y))
        }
        return try XCTUnwrap(PortraitGroom(binding: skin, samples: samples))
    }

    func testGroomRejectsMissingOrMismatchedGeometryBeforeRendering() throws {
        typealias Sample = PortraitGroom.Sample
        let hair = try part()
        let a = try XCTUnwrap(Sample(surface: .scalp, acrossMetres: -2, alongMetres: 2))
        let b = try XCTUnwrap(Sample(surface: .lock, acrossMetres: 0, alongMetres: 0))
        for invalid: Float in [.nan,.infinity,-.infinity,-2.001,2.001] {
            XCTAssertNil(Sample(surface: .ribbon, acrossMetres: invalid, alongMetres: 0))
            XCTAssertNil(Sample(surface: .lock, acrossMetres: 0, alongMetres: invalid))
        }
        for samples in [[a,a,a], [b,a,a,a], [a,a,a,b], [b,b,b,b,b]] {
            XCTAssertNil(PortraitGroom(binding: hair, samples: samples))
        }
        let chart = try comb(hair)
        let other = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let fit = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.hair]))
        let pair = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.hair, other:.hair]))
        let face = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face, other:.hair]))
        XCTAssertNil(pair.fittingGroom([id:chart]))
        XCTAssertNil(face.fittingGroom([id:chart]))
        XCTAssertNil(fit.fittingGroom([:]))
        XCTAssertNil(fit.fittingGroom([other:chart]))
        XCTAssertNil(fit.fittingGroom([id:chart], rootTransmission: .one))
        XCTAssertNil(face.fittingGroom([other:chart], rootTransmission: .zero))
        let complete = try XCTUnwrap(fit.fittingGroom([id:chart]))
        let changed = try part(atZ: 0.0181)
        XCTAssertThrowsError(try make(changed,complete)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidPose)
        }
        let mesh = hair.mesh
        let alternate = try XCTUnwrap(SceneMesh(vertices: mesh.vertices, indices: [0,1,3,1,2,3],
            materials: mesh.materials, submeshes: mesh.submeshes))
        let otherDiagonal = try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: alternate,
                                                      influences: hair.influences))
        XCTAssertThrowsError(try make(otherDiagonal,complete)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidPose)
        }
        _ = try draw(make(hair,complete))
    }

    func testGroomHairlineAbsorptionRequiresATintAndMeasuredRoots() throws {
        let hair = try part()
        let chart = try comb(hair)
        let head = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let guide = try XCTUnwrap(HairlineGuide(roots: [-0.02,0.02].map { x in
            try XCTUnwrap(HairlineGuide.Root(position: [x,0.036,0.018], inward: [0,1,0]))
        }))
        let rig = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.hair,head:.face], hairline: guide))
        let bald = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.hair], hairline: guide))
        XCTAssertNil(bald.fittingGroom([id: chart], rootTransmission: .one))
        for bad: Float in [-0.001,1.001,.nan,.infinity] {
            XCTAssertNil(rig.fittingGroom([id: chart],rootTransmission: [0,bad,0.2]))
        }
        let tint = SIMD3<Float>(0.3,0.2,0.1)
        let fitted = try XCTUnwrap(rig.fittingGroom([id:chart],rootTransmission:tint))
        XCTAssertEqual(fitted.rootTransmission,tint)
        // The underlayer is signed. The side on the cap uses unsigned
        // distance, so leaving the 20 mm radius cannot paint a second root.
        func distance(_ x: Float, _ y: Float, part: SceneRenderIdentifier) -> Float {
            fitted.rootDistance(part,.init(position: [x,0.036+y,0.018], normal: [0,0,1]))
        }
        for end: Float in [-0.02,0.02] {
            XCTAssertLessThan(distance(end,0,part:head), -0.013)
            XCTAssertGreaterThan(distance(end,0,part:id), 0.013)
        }
        XCTAssertEqual(distance(0,0,part:id),0,accuracy:1e-7)
        XCTAssertLessThan(distance(0,-0.004,part:head),0)
        XCTAssertGreaterThan(distance(0,-0.004,part:id),0)
        for offset: Float in [-0.0199,-0.0201,0.0199,0.0201] {
            XCTAssertGreaterThan(distance(0,offset,part:id),0.013)
            XCTAssertLessThan(distance(0,offset,part:head),-0.013)
        }
        let replaced = try XCTUnwrap(fitted.fittingGroom([id:chart]))
        XCTAssertNil(replaced.rootTransmission)
        let point = SceneMesh.Vertex(position: [0,0.0161,0.018],normal: [0,0,1])
        XCTAssertGreaterThan(replaced.rootDistance(id,point),0.013)
        XCTAssertLessThan(replaced.rootDistance(head,point),-0.019)
        XCTAssertEqual(replaced.rootDistance(head,point),rig.rootDistance(head,point))
        XCTAssertEqual(rig.rootDistance(id,point),rig.rootDistance(head,point))
        XCTAssertTrue(rig.groom.isEmpty)
    }

    func testGroomTransmissionAffectsOnlySkinNearTheMeasuredRoots() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let hairID = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let face = try part(tiny: true)
        let hair = try part(atX: 0.10)
        let chart = try comb(hair)
        let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 2, maximumInstances: 2,
            maximumResourceBytes: 1<<20, maximumTextures: 2, maximumDrawCalls: 2))
        func skin(guideY: Float, transmission: Float) throws -> Int {
            let roots = try [-0.02,0.02].map { x in
                try XCTUnwrap(HairlineGuide.Root(position: [x,guideY,0.018], inward: [0,1,0]))
            }
            let guide = try XCTUnwrap(HairlineGuide(roots: roots))
            let rig = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face,hairID:.hair],
                                                hairline: guide, trianglePolicy: .fineDetail))
            let fit = try XCTUnwrap(rig.fittingGroom([hairID:chart], rootTransmission: .init(repeating: transmission)))
            let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, staticMeshes: [],
                parts: [(id,face),(hairID,hair)], portrait: [id:.complexion(profile),hairID:.fiber],
                rig: fit, budget: budget)
            let image = try draw(renderer,fieldOfView: 0.006,additionalPart: hairID)
            return Int(image[(32*64+32)*4+2])
        }
        let clear = try skin(guideY: 0.036, transmission: 1)
        XCTAssertGreaterThan(clear, try skin(guideY: 0.036, transmission: 0.1) + 30)
        XCTAssertEqual(clear, try skin(guideY: 0.052, transmission: 0.1))
    }

    // Subtract the untinted view to isolate the roots on a uniform patch.
    private func rootSignal(centre: SIMD3<Float>, turn: simd_quatf, fov: Float) throws -> [Int] {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let hairID = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let hair = try part(atX: 0.32)
        let chart = try comb(hair)
        let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 2, maximumInstances: 2,
            maximumResourceBytes: 1<<20, maximumTextures: 2, maximumDrawCalls: 2))
        let original = try part(paletteUV: .zero)
        let points = original.mesh.vertices.map { v -> SceneMesh.Vertex in
            let offset = (v.position - [0,0.036,0.018]) * 0.25
            return .init(position: centre + turn.act(offset), normal: turn.act(v.normal), uv: v.uv)
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: points, indices: original.mesh.indices,
            materials: original.mesh.materials, submeshes: original.mesh.submeshes))
        let patch = try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: mesh, influences: original.influences))
        let roots = try [-Float(0.037),0.037].map { dx in
            try XCTUnwrap(HairlineGuide.Root(position: centre + turn.act([dx,0.005,0]), inward: [0,1,0]))
        }
        let line = try XCTUnwrap(HairlineGuide(roots: roots))
        let rig = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.face,hairID:.hair], hairline: line))
        let transform = try XCTUnwrap(Skeleton.Transform(
            translation: [0,0.036,0.018] - turn.inverse.act(centre), rotationXYZW: turn.inverse.vector))
        let pose = try XCTUnwrap(skeleton.pose(localTransforms: [transform]))
        func tone(_ transmission: Float) throws -> [Int] {
            let fit = try XCTUnwrap(rig.fittingGroom([hairID:chart], rootTransmission: .init(repeating: transmission)))
            let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, staticMeshes: [],
                parts: [(id,patch),(hairID,hair)], portrait: [id:.complexion(profile),hairID:.fiber],
                rig: fit, budget: budget)
            let pixels = try draw(renderer,fieldOfView: fov,pose: pose,additionalPart: hairID)
            return (0..<4096).map { Int(pixels[$0*4+2]) }
        }
        let plain = try tone(1), shaded = try tone(0.1)
        return zip(plain,shaded).map { $0 - $1 }
    }

    func testRootStrandsStayDistinctAroundBothTemplesAndAcrossTheNape() throws {
        let angles: [Float] = [-.pi/2, .pi/2, -2 * .pi/3, 2 * .pi/3, .pi]
        for angle in angles {
            let turn = simd_quatf(angle: angle, axis: [0,1,0])
            let centre = SIMD3<Float>(0,0.036,-0.112) + turn.act([0,0,0.072])
            let signal = try rootSignal(centre: centre, turn: turn, fov: 0.046)
            var steps = [Int]()
            for y in 28..<36 {
                for x in 9..<55 {
                    let i = y*64+x
                    steps.append(abs(signal[i]-signal[i-1]))
                }
            }
            steps.sort()
            XCTAssertGreaterThan(steps[steps.count*3/4], 2, "root direction collapsed at \(angle)")
        }
    }

    func testRootSignalNearTheCrownHasNoPoleOrOneMillimetreRing() throws {
        let turn = simd_quatf(angle: 0, axis: [0,1,0])
        func sample(_ radius: Float) throws -> Int {
            let bind = SIMD3<Float>(0,0.036,-0.0837 + radius)
            return try rootSignal(centre: bind, turn: turn, fov: 0.006)[32*64+32]
        }
        let centre = try sample(0)
        XCTAssertGreaterThan(centre, 5)
        for r: Float in [-0.00101,-0.00099,0.00099,0.00101] {
            XCTAssertEqual(try sample(r), centre, accuracy: 2, "radius \(r)")
        }
    }

    func testGroomDirectionControlsHighlightsIndependentlyOfBaseUV() throws {
        let skin = try part(tint: .init(repeating: 0.25), alpha: 255, paletteUV: .zero)
        let bare = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .hair]))
        let old = try make(skin,bare)
        func surface(horizontal: Bool) throws -> SceneSnapshotRenderer {
            let fit = try XCTUnwrap(bare.fittingGroom([id:try comb(skin,horizontal:horizontal)]))
            let result = try make(skin,fit)
            XCTAssertEqual(result.logicalResourceByteCount,old.logicalResourceByteCount)
            return result
        }
        let vertical = try surface(horizontal:false), horizontal = try surface(horizontal:true)
        func center(_ image: [UInt8]) -> Double {
            var sum = 0
            for y in 20..<44 {
                for x in 20..<44 { sum += Int(image[(y*64+x)*4+1]) }
            }
            return Double(sum)/(24*24)
        }
        let side: SIMD3<Float> = [0.72,0,1], top: SIMD3<Float> = [0,0.72,1]
        let before = try draw(vertical,keyDirection:side)
        XCTAssertGreaterThan(center(before),try center(draw(horizontal,keyDirection:side))+2)
        XCTAssertGreaterThan(try center(draw(horizontal,keyDirection:top)),
                             try center(draw(vertical,keyDirection:top))+2)
        XCTAssertTrue(try draw(vertical,keyDirection:side) == before)
        XCTAssertTrue(try draw(old,keyDirection:side) != before)
        // A reflected placement must not leak into either hair selector.
        XCTAssertEqual(try center(draw(old, keyDirection: top, mirrorX: true)),
                       try center(draw(old, keyDirection: top)), accuracy: 1)
        XCTAssertGreaterThan(try center(draw(horizontal, keyDirection: top, mirrorX: true)),
                             try center(draw(vertical, keyDirection: top, mirrorX: true))+2)
        let blocker = try XCTUnwrap(SceneSunBlocker(minimum: WorldPosition(meters: [-1,-1,0.064])!,
                                                    maximum: WorldPosition(meters: [1,1,0.082])!))
        let shade = try draw(vertical,keyDirection:side,blocker:blocker,expectLight:false)
        XCTAssertTrue(shade == (try draw(vertical,intensity:0,keyDirection:side)))
        XCTAssertTrue(try draw(vertical,keyDirection:side) == before)
    }

    private func blackSky() throws -> SceneAtmosphere {
        try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 0,
            reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false,
            skylight: .init(zenith: .zero, ground: .zero)))
    }

    func testGroomBacklightFollowsTintAndDistinguishesSelfShadowFromOcclusion() throws {
        let sky = try blackSky()
        let center = (32*64 + 32)*4
        let rear = SIMD3<Float>(0,0,-1)
        let card = try part(alpha: 255)
        let bare = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.hair]))
        let fit = try XCTUnwrap(bare.fittingGroom([id:try comb(card,kind:.ribbon)]))
        let reference = try draw(make(card,fit),atmosphere:sky,keyDirection:rear)
        let renderer = try make(card,fit,bytes:8<<20,shadow:true)
        let on = try draw(renderer,atmosphere:sky,keyDirection:rear,shadow:true,expectLight:false)
        XCTAssertGreaterThan(reference[center+2],40)
        let pigment = try part(tint:.zero,alpha:255)
        let black = try draw(make(pigment,fit),atmosphere:sky,keyDirection:rear,expectLight:false)
        let box = try XCTUnwrap(SceneSunBlocker(minimum: WorldPosition(meters: [-1,-1,-0.09])!,
                                                maximum: WorldPosition(meters: [1,1,-0.06])!))
        let shade = try draw(renderer,atmosphere:sky,keyDirection:rear,blocker:box,shadow:true,expectLight:false)
        for c in center..<(center+3) {
            XCTAssertEqual(on[c],reference[c],accuracy:1)
            XCTAssertEqual(black[c],0)
            XCTAssertEqual(shade[c],0)
        }
    }

    func testGroomLocalLightingStaysOnTheSameSideOfAGrazingRibbon() throws {
        let sky = try blackSky()
        let bare = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.hair]))
        let center = (32*64+32)*4
        var returns = [UInt8]()
        // Sweep through the view tangent. Compare the same lit side at
        // both origins, then turn off the key to rule out a black patch.
        for z: Float in [0.0015,0.001775,0.00205,0.00225,0.0025] {
            let card = try part(normal:[0,-sqrt(1-z*z),z],alpha:255)
            let fit = try XCTUnwrap(bare.fittingGroom([id:try comb(card,kind:.ribbon,horizontal:true)]))
            let renderer = try make(card,fit)
            let key = SIMD3<Float>(0,0.82,-1)
            func sample(_ y: Double) throws -> [UInt8] {
                try draw(renderer,atmosphere:sky,keyDirection:key,expectLight:false,litOffsetY:y)
            }
            let near = try sample(0), far = try sample(1792)
            let dark = try draw(renderer,atmosphere:sky,intensity:0,keyDirection:key,litOffsetY:0)
            XCTAssertGreaterThan(Int(near[center+2])-Int(dark[center+2]),40)
            returns.append(near[center+2])
            for c in center..<(center+3) {
                XCTAssertLessThanOrEqual(abs(Int(near[c])-Int(far[c])),3,"z = \(z)")
            }
        }
        XCTAssertLessThanOrEqual(Int(returns.max()!)-Int(returns.min()!),3)
    }

    func testGroomCollapsedChartIsFiniteAndDoesNotEmitOrAlterTheMask() throws {
        let hair = try part(alpha:255, paletteUV:.zero)
        let bare = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id:.hair]))
        let black = try blackSky()
        for kind: PortraitGroom.Surface in [.scalp,.lock,.ribbon] {
            let chart = try comb(hair,kind:kind,flat:true)
            let fit = try XCTUnwrap(bare.fittingGroom([id:chart]))
            let renderer = try make(hair,fit,bytes:8<<20,shadow:true)
            let center = (32*64 + 32)*4
            let on = try draw(renderer,atmosphere:black,shadow:true)
            XCTAssertLessThan(on[center+2],255)
            let unlit = try draw(renderer,atmosphere:black,intensity:0,shadow:true)
            XCTAssertEqual(Array(unlit[center..<(center+3)]),[0,0,0])
            let cutout = try part(alpha:0, paletteUV:.zero)
            let clear = try draw(make(cutout,fit,bytes:8<<20,shadow:true),
                                 atmosphere:black,shadow:true,expectLight:false)
            XCTAssertEqual(Array(clear[center..<(center+3)]),[0,0,0])
        }
    }
}

extension PortraitRigTests {
    func testLockLinesMustFollowUnbranchedEdgesInTheOriginalPartition() throws {
        let skin = try part()
        let scalp = try comb(skin)
        XCTAssertNil(scalp.followingLockEdges())
        XCTAssertNil(try comb(skin, kind: .lock, flat: true).followingLockEdges())
        let original = try comb(skin, kind: .lock)
        let fit = try XCTUnwrap(original.followingLockEdges())
        XCTAssertNil(original.edges)
        XCTAssertEqual(fit.edges, [[0,3], [1,2], [1,2], [0,3]])
        func lines(_ uv: [SIMD2<Float>]) throws -> PortraitGroom? {
            let samples = try uv.map { pair in
                try XCTUnwrap(PortraitGroom.Sample(surface: .lock, acrossMetres: pair.x, alongMetres: pair.y))
            }
            return try XCTUnwrap(PortraitGroom(binding: skin, samples: samples)).followingLockEdges()
        }
        XCTAssertNil(try lines([[0,0], [1,1], [2,0], [0,1]])) // no matching edge
        XCTAssertNil(try lines([[0,0], [1,1], [1,1], [0,1]])) // zero run
        XCTAssertNil(try lines([[0,0], [0,1], [1,0], [0,2]])) // two forward edges at 0
        XCTAssertNil(try lines([[0,1], [1,1], [0,2], [1,0]])) // vertices 1 and 3 are isolated
        XCTAssertNil(try lines([[0,0], [1,1], [1,0], [0,1]])) // opposed lanes on one quad
        let reversed = try XCTUnwrap(lines([[1,1], [0,1], [0,0], [1,0]]))
        XCTAssertEqual(reversed.edges, [[3,0], [2,1], [2,1], [3,0]])
        let raw = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .hair]))
        let complete = try XCTUnwrap(raw.fittingGroom([id: fit]))
        XCTAssertThrowsError(try make(part(atZ: 0.0181), complete)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidPose)
        }
    }

    func testLockHighlightsFadeAsTheirDirectionProjectsToZero() throws {
        let sky = try blackSky()
        let hair = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .hair]))
        let skin = try part(normal: simd_normalize([0,1,0.02]), alpha: 255)
        let flat = try comb(skin, kind: .lock)
        let edge = try XCTUnwrap(flat.followingLockEdges())
        let alongX = try XCTUnwrap(comb(skin, kind: .lock, horizontal: true).followingLockEdges())
        func red(_ chart: PortraitGroom) throws -> UInt8 {
            let rig = try XCTUnwrap(hair.fittingGroom([id: chart]))
            let result = try draw(make(skin,rig), atmosphere: sky, intensity: 8,
                                  keyDirection: [0,-1,-1], expectLight: false)
            return result[(38 * 64 + 32) * 4 + 2]
        }
        // The unfiltered legacy chart and a transverse chord both catch
        // the backlight. The nearly normal chord must not sparkle.
        XCTAssertGreaterThan(try red(flat), 8)
        XCTAssertGreaterThan(try red(alongX), 8)
        XCTAssertEqual(try red(edge), 0)
    }

    func testLockHighlightCrossesABendAndFollowsThePosedMesh() throws {
        let patch = try part(tint: .init(repeating: 0.25), alpha: 255, paletteUV: .zero)
        let rows: [Float] = [-0.021, 0, 0.021]
        var vertices = [SceneMesh.Vertex]()
        var samples = [PortraitGroom.Sample]()
        for y in rows {
            for x: Float in [-0.016, 0.016] {
                let position: SIMD3<Float> = [x + max(0, y * 0.64), 0.036 + y, 0.018]
                vertices.append(.init(position: position, normal: [0,0,1]))
                samples.append(try XCTUnwrap(.init(surface: .lock, acrossMetres: x, alongMetres: y)))
            }
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,3,0,3,2,2,3,5,2,5,4],
            materials: patch.mesh.materials, submeshes: [.init(indexRange: 0..<12, material: .init(rawValue: 1))!]))
        let skin = try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: mesh,
            influences: Array(repeating: patch.influences[0], count: vertices.count)))
        let simple = try XCTUnwrap(PortraitGroom(binding: skin, samples: samples))
        let edges = try XCTUnwrap(simple.followingLockEdges())
        XCTAssertEqual(edges.edges, [[0,2], [1,3], [0,4], [1,5], [2,4], [3,5]])
        let hair = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .hair]))
        let flat = try make(skin, XCTUnwrap(hair.fittingGroom([id: simple])))
        let fitted = try XCTUnwrap(hair.fittingGroom([id: edges]))
        let smooth = try make(skin, fitted)
        XCTAssertEqual(flat.logicalResourceByteCount, smooth.logicalResourceByteCount)

        func jump(_ pixels: [UInt8]) -> Double {
            func mean(_ row: Int) -> Double {
                var sum = 0
                for x in 20..<44 { sum += Int(pixels[(row*64+x)*4+1]) }
                return Double(sum) / 24
            }
            return abs(mean(31) - mean(32))
        }
        let side: SIMD3<Float> = [1,0,1]
        let prior = try draw(flat, keyDirection: side)
        let current = try draw(smooth, keyDirection: side)
        XCTAssertGreaterThan(jump(prior), 4)
        XCTAssertLessThan(jump(current), 0.45 * jump(prior))
        let turn = simd_quatf(angle: .pi / 2, axis: [0,0,1])
        let rotated = try XCTUnwrap(skeleton.pose(localTransforms: [
            .init(translation: [0.036,0.036,0], rotationXYZW: turn.vector)!
        ]))
        let tilted = try draw(smooth, pose: rotated, keyDirection: side)
        let center = (32*64+32)*4
        XCTAssertLessThan(tilted[center+1], current[center+1])
        let dark = try draw(smooth, atmosphere: blackSky(), intensity: 0)
        XCTAssertEqual(Array(dark[center..<(center+3)]), [0,0,0])
        // Request a real vertex update. A neutral hair-only rig has no
        // pending geometry until a contour has moved the lock.
        let offset = try XCTUnwrap(SkinContour.Control(center: [0,0.036,0.018],
                                                       radii: [0.03,0.03,0.03], offset: [0.003,0,0]))
        try smooth.applyPortrait(.neutral, contours: [id: XCTUnwrap(SkinContour(controls: [offset]))])
        XCTAssertFalse(try draw(smooth, keyDirection: side) == current)
        _ = try draw(smooth, abandon: true)
        try smooth.applyPortrait(.neutral)
        XCTAssertTrue(try draw(smooth, keyDirection: side) == current)
        let shadowed = try make(skin, fitted, bytes: 8<<20, shadow: true)
        _ = try draw(shadowed, keyDirection: side, shadow: true)
    }
}

extension PortraitRigTests {
    private typealias Fabric = PortraitRig.WovenFabric

    private func woven(_ relief: Float, sheen: Float = 0.65) throws -> PortraitRig {
        let surface = try XCTUnwrap(Fabric(threadSpacingMetres: 0.0008, relief: relief,
                                           sheen: sheen, wetDarkening: 0.41))
        let base = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .garment]))
        return try XCTUnwrap(base.fittingFabrics([id: surface]))
    }

    func testWovenFabricRejectsWrongRegionAndRestoresTheOriginalMaterial() throws {
        for bad: Float in [-1, 0, 0.00024, 0.00301, .infinity, .nan] {
            XCTAssertNil(Fabric(threadSpacingMetres: bad, relief: 0, sheen: 0, wetDarkening: 0))
        }
        for bad: Float in [-0.01, 1.01, .infinity, .nan] {
            XCTAssertNil(Fabric(threadSpacingMetres: 0.001, relief: bad, sheen: 0, wetDarkening: 0))
            XCTAssertNil(Fabric(threadSpacingMetres: 0.001, relief: 0, sheen: bad, wetDarkening: 0))
            XCTAssertNil(Fabric(threadSpacingMetres: 0.001, relief: 0, sheen: 0, wetDarkening: bad))
        }
        XCTAssertNil(Fabric(threadSpacingMetres: 0.003, relief: 0, sheen: 0, wetDarkening: 0.66))
        let fabric = try XCTUnwrap(Fabric(threadSpacingMetres: 0.00025, relief: 1, sheen: 1, wetDarkening: 0.65))
        let face = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .face]))
        XCTAssertNil(face.fittingFabrics([id: fabric]))
        let base = try XCTUnwrap(PortraitRig(anatomy: anatomy, regions: [id: .garment]))
        let fitted = try XCTUnwrap(base.fittingFabrics([id: fabric]))
        XCTAssertNil(fitted.fittingFabrics([SceneRenderIdentifier(rawValue: 2)!: fabric]))
        let patch = try part()
        let previous = try make(patch, base)
        let candidate = try make(patch, fitted)
        let restored = try make(patch, XCTUnwrap(fitted.fittingFabrics([:])))
        XCTAssertEqual(candidate.logicalResourceByteCount, previous.logicalResourceByteCount)
        let original = try draw(previous)
        XCTAssertNotEqual(try draw(candidate), original)
        XCTAssertEqual(try draw(restored), original)
    }

    func testWovenReliefFadesWithDistanceAndSurvivesAConstantUVChart() throws {
        let patch = try part(paletteUV: [0.5,0.5])
        let cloth = try make(patch, woven(1)), smooth = try make(patch, woven(0))
        let close = try draw(cloth, fieldOfView: 0.031)
        let plain = try draw(smooth, fieldOfView: 0.031)
        let changed = zip(close, plain).filter { abs(Int($0)-Int($1)) > 3 }.count
        XCTAssertGreaterThan(changed, 1024)
        XCTAssertEqual(try draw(cloth), try draw(smooth))
        let storm = try XCTUnwrap(WeatherConsequenceState(rainIntensity: 1, fogDensity: 0,
                                                           windSpeedMPS: 2, puddleWetness: 1))
        var wet = CharacterSurfaceState()
        for tick in 0..<60 {
            XCTAssertTrue(wet.advance(weather: storm, shelter: tick < 45 ? 0 : 1, exertion: 0,
                                      soilContact: 0, seconds: 0.1))
        }
        XCTAssertGreaterThan(wet.fabric, 0.5)
        try cloth.applyPortrait(.neutral, condition: wet)
        let retained = try draw(cloth, fieldOfView: 0.031)
        func dye(_ pixels: [UInt8]) -> Int {
            stride(from: 2, to: pixels.count, by: 4).reduce(0) { $0 + Int(pixels[$1]) }
        }
        XCTAssertLessThan(dye(retained), dye(close) * 95 / 100)
        try cloth.applyPortrait(.neutral, condition: .init())
        XCTAssertEqual(try draw(cloth, fieldOfView: 0.031), close)
    }

    func testWovenNormalStaysOnTheSameSideOfTheKeyAtTheSilhouette() throws {
        let fit = try woven(0)
        let sky = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 0,
            reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false,
            skylight: .init(zenith: .zero, ground: .zero)))
        let center = 4*(64*32+32)
        let key = SIMD3<Float>(0,0.82,1)
        for shadow in [false,true] {
            for z: Float in [-0.012,0.012,0.001775] {
                let patch = try part(normal: [0,-sqrt(1-z*z),z])
                let renderer = try make(patch,fit,bytes: 8<<20,shadow: shadow)
                // The interpolated normal always points down. Move the eye and
                // cloth together, with and without an eye-relative emitter.
                for y: Double? in [nil,0,1792] {
                    let image = try draw(renderer, atmosphere: sky, keyDirection: key,
                                         shadow: shadow, expectLight: false, litOffsetY: y)
                    for c in center..<(center+3) {
                        XCTAssertLessThanOrEqual(image[c], 1, "z=\(z), y=\(String(describing: y)), shadow=\(shadow)")
                    }
                }
            }
        }
    }

    func testWovenLightingSurvivesMirroredPlacement() throws {
        let fit = try woven(0)
        let patch = try part(normal: simd_normalize(SIMD3<Float>(0,0.65,1)))
        let sky = try blackSky()
        for shadow in [false,true] {
            let renderer = try make(patch, fit, bytes: 8<<20, shadow: shadow)
            let a = try draw(renderer, atmosphere: sky, keyDirection: [0,1,0.3], shadow: shadow)
            let b = try draw(renderer, atmosphere: sky, keyDirection: [0,1,0.3], shadow: shadow, mirrorX: true)
            XCTAssertGreaterThan(a[4*(64*32+32)+2], 60)
            for x in [18,32,41] {
                for c in 0..<3 {
                    let original = a[4*(64*32+x)+c]
                    let mirrored = b[4*(64*32+63-x)+c]
                    XCTAssertLessThanOrEqual(abs(Int(original)-Int(mirrored)), 1, "shadow=\(shadow)")
                }
            }
        }
    }

    func testWovenSheetKeepsItsResponseWhenViewedFromBehind() throws {
        let fit = try woven(1)
        let n = simd_normalize(SIMD3<Float>(-0.18,0.65,1))
        for shadow in [false,true] {
            let front = try make(part(normal: n), fit, bytes: 8<<20, shadow: shadow)
            let back = try make(part(normal: -n, reverse: true), fit, bytes: 8<<20, shadow: shadow)
            let a = try draw(front, fieldOfView: 0.031, keyDirection: [0,1,0.3], shadow: shadow)
            let b = try draw(back, fieldOfView: 0.031, keyDirection: [0,1,0.3], shadow: shadow)
            XCTAssertGreaterThan(a[4*(64*32+32)+2], 80)
            let difference = zip(a,b).map { abs(Int($0) - Int($1)) }.max()
            XCTAssertLessThanOrEqual(try XCTUnwrap(difference), 1)
        }
    }

    // Integrate uniform incoming directions independently of the fitted
    // function in the shader. Both sides of the azimuth are symmetric.
    private func fibreReturn(_ v: Double) -> Double {
        let count = 256
        var total = 0.0
        for y in 0..<count {
            let l = (Double(y) + 0.5) / Double(count)
            let side = sqrt((1-v*v)*(1-l*l))
            for x in 0..<count {
                let azimuth = (Double(x) + 0.5) * .pi / Double(count)
                let h = (v+l) / sqrt(2*(1+v*l+side*cos(azimuth)))
                let d = 3 * pow(1-h*h, 2) / Double.pi
                total += d * l / (4*(l+v-l*v))
            }
        }
        return 2 * Double.pi * total / Double(count*count)
    }

    func testWovenSheenFollowsTheSkyAndKeyOcclusion() throws {
        let sky = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 0,
            reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false,
            skylight: .init(zenith: .one, ground: .one)))
        let center = 4*(64*32+32)+2
        for v in [0.06, 0.23, 0.56, 0.96] {
            let n = SIMD3<Float>(Float(sqrt(1-v*v)), 0, Float(v))
            let patch = try part(normal: n, tint: .zero)
            let cloth = try make(patch, woven(0, sheen: 1))
            let levels = try draw(cloth, atmosphere: sky, intensity: 0)
            let linear = pow((Double(levels[center])/255 + 0.055)/1.055, 2.4)
            let expected = 0.82 * hemisphericalReturn(cosView: v, roughness: 0.768) + 0.18 * fibreReturn(v)
            XCTAssertEqual(linear, expected, accuracy: 0.01, "N.V = \(v)")
            if v == 0.23 {
                let blocker = try XCTUnwrap(SceneSunBlocker(minimum: WorldPosition(meters: [-1,-1,0.06])!,
                                                           maximum: WorldPosition(meters: [1,1,0.1])!))
                let key = SIMD3<Float>(0,0,1)
                let bare = try make(patch, woven(0, sheen: 0))
                let lit = try draw(cloth,keyDirection: key)
                XCTAssertGreaterThan(lit[center], try draw(bare,keyDirection: key)[center] + 8)
                for shadow in [false,true] {
                    let receiver = try make(patch, woven(0, sheen: 1), bytes: 8<<20, shadow: shadow)
                    let covered = try draw(receiver, keyDirection: key, blocker: blocker, shadow: shadow,
                                           expectLight: false)
                    XCTAssertEqual(covered[center], 0)
                    XCTAssertGreaterThan(try draw(receiver, keyDirection: key, shadow: shadow)[center], 0)
                    XCTAssertEqual(try draw(receiver, intensity: 0, keyDirection: key, shadow: shadow)[center], 0)
                }
            }
        }
    }
}
