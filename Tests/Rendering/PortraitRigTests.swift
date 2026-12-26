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
                      tint: SIMD3<Float> = .one) throws -> SkinBinding {
        let c: SIMD3<Float> = eye ? anatomy.positiveEye + [0,0,0.012] : [0,0.036,0.018]
        let r: Float = tiny ? 0.0004 : (eye ? 0.005 : 0.022)
        let vertices = [SIMD2<Float>(0,0),[1,0],[1,1],[0,1]].map { uv in
            SceneMesh.Vertex(position: c + SIMD3(2*uv-1,0)*r, normal: normal, uv: uv)
        }
        let image = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [143,90,58,171]))
        let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: tint,
            baseColor: image, metallicRoughness: .init(metallic: 0, roughness: 0.6),
            clearcoatFactor: eye ? 1 : 0, clearcoatRoughnessFactor: 0.17))
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,2,0,2,3],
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
                      atmosphere: SceneAtmosphere? = nil, intensity: Float = 3,
                      pose: Skeleton.Pose? = nil, keyDirection: SIMD3<Float> = [0.6,0.3,1],
                      blocker: SceneSunBlocker? = nil, shadow: Bool = false, expectLight: Bool = true) throws -> [UInt8] {
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let body = try XCTUnwrap(SceneRenderPose(position: origin, orientation: .identity))
        let instance = SceneRenderInstance(identifier: id, entityIdentifier: id, meshIdentifier: id,
                                          previousPose: body, currentPose: body)
        let position = try XCTUnwrap(WorldPosition(meters: eye ? [0.031,0,0.13] : [0,0.036,0.24]))
        let camera = SceneCameraPose(position: position, orientation: .identity)
        let lens = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: eye ? 0.12 : 0.25,
            aspectRatio: 1, nearPlaneMeters: 0.055, farPlaneMeters: 10))
        let key = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: keyDirection,
                                                             linearColor: .one, intensity: intensity))
        let view = try XCTUnwrap(SceneRenderView(identifier: id, previousCameraPose: camera,
            currentCameraPose: camera, projection: lens, worldOrigin: origin,
            maximumAxisOffsetMeters: 16, directionalLight: key))
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1,
                                                               maximumLogicalBytes: 16384))
        let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [view], instances: [instance], budget: budget, localLights: nil, atmospheres: atmosphere.map { [id:$0] } ?? [:],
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
        XCTAssertEqual(stats.drawCalls, shadow && intensity > 0 ? 2 : 1)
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
