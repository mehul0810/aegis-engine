import AegisCore
import AegisAssets
import AegisMetal
import Foundation
import Metal
import simd

/// The interactive and offscreen lab use the same AEGIS renderer and pose sampler.
@MainActor
final class CharacterLab {
    typealias ID = SceneRenderIdentifier
    typealias Failure = CharacterLabAsset.Failure
    typealias V = SIMD3<Float>
    static let width = 640, height = 896
    private(set) var design = CharacterDesign()
    private(set) var sculpt: CharacterSculpt?
    var heightScale: Float { sculpt?.heightScale ?? 1 }

    func apply(_ edited: CharacterDesign) throws {
        guard edited != design else { return }
        guard model.detailed || !edited.extended else { throw Failure.invalidPack }
        let candidate = CharacterSculpt(edited, model: model)
        try candidate.apply(to: self)
        sculpt = edited.neutral ? nil : candidate
        design = edited
    }

    // Keep gaze rotations centered on the moved orbital pivots. The rest
    // skeleton stays immutable, including its original inverse bind matrices.
    private func fittedPose(_ pose: Skeleton.Pose) throws -> Skeleton.Pose {
        guard let sculpt else { return pose }
        var locals = pose.locals
        for i in [11, 21] {
            let eye = model.joints[i]
            let shift = sculpt.eyeCenter(eye) - eye
            let old = locals[i]
            let r = simd_quatf(vector: old.rotationXYZW)
            guard let adjusted = Skeleton.Transform(translation: old.translation + (shift - r.act(shift)),
                                                     rotationXYZW: old.rotationXYZW, scale: old.scale)
            else { throw Failure.invalidPose }
            locals[i] = adjusted
            let travel = i == 11 ? sculpt.lidTravel.x : sculpt.lidTravel.y
            guard travel != 1 || sculpt.lowerLidArc > 0 else { continue }
            for j in [i + 1, i == 11 ? 25 : 26] {
                let rest = model.rig.restPose.locals[j].translation
                let lid = locals[j]
                var endpoint = lid.translation
                let rise = endpoint.y - rest.y
                endpoint.y += rise * (travel - 1)
                endpoint.z += max(0, rise) * sculpt.lowerLidArc
                guard let fitted = Skeleton.Transform(translation: endpoint, rotationXYZW: lid.rotationXYZW,
                                                        scale: lid.scale) else { throw Failure.invalidPose }
                locals[j] = fitted
            }
        }
        guard let fitted = model.rig.pose(localTransforms: locals) else { throw Failure.invalidPose }
        return fitted
    }

    // Build only for a fitted hairstyle. All cast members on this pack
    // share the same skin in bind space, even after an undo or a pose cut.
    private(set) lazy var scalp: CharacterScalp? = {
        let base = CharacterSculpt(.init(), model: model)
        return CharacterScalp(model: model, eye: base.eye, units: base.units)
    }()
    private(set) lazy var browFit = CharacterBrowFit(model)
    let model: CharacterLabAsset
    let pack: CharacterAssetPack
    let scenario: CharacterLabScenario?
    private(set) var inspectionCamera: (position: V, orientation: simd_quatf, fov: Float)?
    private(set) var gpuMS: Double?
    private(set) var submittedDraws = 0
    let renderer: SceneSnapshotRenderer
    private let viewID = ID(rawValue: 1)!
    private let backdrop = ID(rawValue: 100)!
    private let instances: [SceneRenderInstance]
    private let budget: SceneRenderSnapshotBudget
    private var frameNumber: UInt64 = 0
    let lashCoverage: Bool

    convenience init(url: URL, lashCoverage: Bool = false) throws {
        try self.init(pack: CharacterAssetPack(url: url), scenario: nil, ledger: nil, lashCoverage: lashCoverage)
    }

    init(pack: CharacterAssetPack, scenario: CharacterLabScenario?, ledger: ResourceResidencyBudget?,
         handle: Bool = false, lashCoverage: Bool = false) throws {
        self.lashCoverage = lashCoverage
        self.scenario = scenario
        self.pack = pack
        let base = CharacterLabAsset(pack: pack)
        let asset = scenario?.usesGuides == true ? try base.performanceRig() : base
        if let scenario, [.anatomy, .movement, .interaction, .recovery, .replay].contains(scenario),
           asset.motorBody == nil { throw Failure.invalidPack }
        let prop = try asset.furniture(handle ? .interaction : scenario)
        let meshCount = prop == nil ? 25 : 26
        guard let device = MTLCreateSystemDefaultDevice(),
            let origin = WorldPosition(meters: .zero),
            let placement = SceneRenderPose(position: origin, orientation: .identity, scale: V(repeating: 0.01)),
            let studio = SceneRenderPose(position: origin, orientation: .identity),
            let shadow = SceneSnapshotSkinShadow(radiusMeters: scenario == .movement ? 2.55 : 1.65, centerOffsetMeters: [0, 0.48, scenario == .movement ? 1 : 0]),
            let limits = SceneSnapshotRendererBudget(
                maximumMeshes: meshCount, maximumInstances: meshCount,
                maximumResourceBytes: 128 << 20, maximumTextures: 26, maximumDrawCalls: 24 + meshCount),
            let budget = SceneRenderSnapshotBudget(
                maximumViews: 1, maximumInstances: meshCount, maximumLogicalBytes: 65536)
        else { throw Failure.invalidCapture }
        self.budget = budget
        model = asset
        let background = SceneRenderMesh(identifier: backdrop, mesh: try Self.studio())
        var finishes = [ID: SceneSnapshotRenderer.PortraitMaterial]()
        if asset.detailed {
            for (id, binding) in asset.bindings {
                let handle = binding.mesh.materials[0].handle
                switch handle.rawValue {
                case 0, 1, 7:
                    // Separate curvature from scattering distance. ACL3's head,
                    // exposed body and hand charts use authored patch radii in mm.
                    let patch: Double = handle.rawValue == 0 ? 22 : (handle.rawValue == 1 ? 34 : 20)
                    let radius = max(20, patch * Double(asset.height) / 175)
                    guard let profile = SkinDiffuseProfile(
                        material: handle, radius: radius, lengths: [2.45, 1.05, 0.56])
                    else { throw Failure.invalidPack }
                    finishes[id] = .complexion(profile)
                case 4: finishes[id] = .eye
                case 5, 6: finishes[id] = .fiber
                default: break
                }
            }
        }
        var set = [background]
        let propID = ID(rawValue: 101)!
        if let prop { set.append(SceneRenderMesh(identifier: propID, mesh: prop)) }
        var ribbons = Set<ID>()
        if lashCoverage {
            guard asset.detailed else { throw Failure.invalidPose }
            for (id, part) in asset.bindings where part.mesh.materials[0].handle.rawValue == 8 {
                ribbons.insert(id)
            }
            guard ribbons.count == 1 else { throw Failure.invalidPack }
        }
        renderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb, staticMeshes: set,
            parts: asset.bindings, portrait: finishes, rig: nil, filteredRibbons: ribbons,
            skinShadow: shadow, budget: limits, sharedBudget: ledger)
        var items =
            asset.bindings.map {
                SceneRenderInstance(
                    identifier: $0.0, entityIdentifier: $0.0, meshIdentifier: $0.0,
                    previousPose: placement, currentPose: placement)
            }
        if prop != nil {
            items.append(SceneRenderInstance(identifier: propID, entityIdentifier: propID, meshIdentifier: propID,
                previousPose: studio, currentPose: studio))
        }
        items.append(SceneRenderInstance(identifier: backdrop, entityIdentifier: backdrop, meshIdentifier: backdrop,
            previousPose: studio, currentPose: studio))
        instances = items
    }

    /// A curved seamless sweep. Soft painted floor occlusion is part of the
    /// studio texture. It is stationary and does not simulate a cast shadow.
    private static func studio() throws -> SceneMesh {
        var vertices = [SceneMesh.Vertex]()
        var indices = [UInt16]()
        for i in 0...14 {
            let a = Float(max(0, min(12, i - 1))) * .pi / 24
            let y: Float = i == 14 ? 6 : 1 - cos(a)
            let z: Float = i == 0 ? 4 : -1 - sin(a)
            for side: Float in [-1, 1] {
                vertices.append(
                    .init(
                        position: [6 * side, y, z], normal: [0, cos(a), sin(a)],
                        uv: [0.5 + side * 0.5, (4 - z + y) / 12]))
            }
            if i > 0 {
                let k = UInt16(2 * i)
                indices += [k - 2, k - 1, k, k, k - 1, k + 1]
            }
        }
        var pixels = [UInt8]()
        for row in 0..<512 {
            for col in 0..<512 {
                let x = (Float(col) + 0.5) / 512 * 12 - 6
                let z = 4 - (Float(row) + 0.5) / 512 * 12
                let shade = exp(-10 * x * x - 8 * z * z)
                let glow = exp(-0.29 * x * x - 0.25 * (z + 2.5) * (z + 2.5))
                let level = 72 + 84 * glow - 64 * shade
                pixels += [UInt8(level * 0.87), UInt8(level * 0.96), UInt8(level), 255]
            }
        }
        guard let map = SceneMesh.BaseColor(width: 512, height: 512, rgba: pixels),
            let surface = SceneMesh.MetallicRoughness(metallic: 0, roughness: 1),
            let mesh = SceneMesh(
                vertices: vertices, indices: indices, linearColor: [1, 1, 1],
                baseColor: map, metallicRoughness: surface)
        else { throw Failure.invalidCapture }
        return mesh
    }

    // A single in-flight lab frame owns this scratch pair until the frame
    // completes. The ordinary renderer still takes single-sample targets.
    private var scratch: MTLRenderPassDescriptor?
    private var attemptedSize: SIMD2<Int>?
    private(set) var samples = 1

    var scratchBytes: Int {
        guard let target = scratch?.colorAttachments[0].texture else { return 0 }
        return target.width * target.height * 8
    }

    func releaseSamplingTargets() {
        scratch = nil
        attemptedSize = nil
        samples = 1
    }

    func samplingPass(_ target: any MTLTexture) -> MTLRenderPassDescriptor? {
        guard model.detailed, renderer.canResolvePortrait,
              (target.width <= 1280 && target.height <= 1792)
                || (target.width <= 1920 && target.height <= 1080),
              target.pixelFormat == .bgra8Unorm_srgb else { return nil }
        let w = target.width * 2, h = target.height * 2
        // Cache failure as well as success so a run never silently
        // switches sample counts after a transient allocation denial.
        let size = SIMD2(w, h)
        if attemptedSize == size { return scratch }
        attemptedSize = size
        scratch = nil
        func texture(_ color: Bool) -> (any MTLTexture)? {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: color ? .bgra8Unorm_srgb : .depth32Float,
                width: w, height: h, mipmapped: false)
            d.usage = color ? [.renderTarget, .shaderRead] : .renderTarget
            d.storageMode = .private
            return renderer.device.makeTexture(descriptor: d)
        }
        guard let color = texture(true), let depth = texture(false) else { return nil }
        let p = MTLRenderPassDescriptor()
        p.colorAttachments[0].texture = color
        p.colorAttachments[0].loadAction = .clear
        p.colorAttachments[0].storeAction = .store
        p.depthAttachment.texture = depth
        p.depthAttachment.loadAction = .clear
        p.depthAttachment.storeAction = .dontCare
        p.depthAttachment.clearDepth = 1
        scratch = p
        return p
    }

    enum Detail: String, CaseIterable {
        case eye, hairline, fingertips
    }

    // Follow a rest-space anatomical landmark through the same skin palette
    // as the model. Keep the viewing direction independent of the joint.
    private func closeUp(_ detail: Detail, pose: Skeleton.Pose) throws -> (V, V, Float) {
        guard model.detailed, let palette = model.rig.skinningMatrices(for: pose)
        else { throw Failure.invalidPose }
        let male = model.name.hasPrefix("M")
        func anchor(_ joint: Int, _ point: V) -> V {
            let p = palette[joint] * SIMD4(sculpt?.move(point, hair: detail == .hairline && design[CharacterDesign.Trait.hairstyle.key] == 0) ?? point, 1)
            return V(p.x,p.y,p.z) / 100
        }
        switch detail {
        case .eye:
            return (anchor(4, model.joints[11] + V(0, 0.31, 1.5)), [0, 0, 0.48], 0.132)
        case .hairline:
            let fringe = male ? V(-3.7, 5.7, 2.3) : V(-4.0, 5.4, 2.2)
            return (anchor(4, model.joints[11] + fringe), [0, 0.09, 0.55], 0.275)
        case .fingertips:
            let distal = male ? V(5.1, -12.4, 9.6) : V(4.2, -11.3, 8.3)
            return (anchor(10, model.joints[10] + distal), [0, -0.18, 0.46], 0.196)
        }
    }

    func draw(
        tick: Int, portrait: Bool, yaw: Float, hand: Bool = false, grazing: Bool = false,
        detail: Detail? = nil, pose supplied: Skeleton.Pose? = nil, shot: CharacterLabShot = .init(),
        filter: SceneSnapshotRenderer.PortraitResolveFilter = .box, allowSingleSample: Bool = false,
        pass: MTLRenderPassDescriptor, sharedPass: MTLRenderPassDescriptor? = nil, last: Bool = true,
        finish: (SceneSnapshotFrame) throws -> Void
    ) throws {
        guard let texture = pass.colorAttachments[0].texture else { throw Failure.invalidCapture }
        let aspect = Float(texture.width) / Float(texture.height)
        let pose = try fittedPose(supplied ?? model.pose(tick: tick))
        var target = portrait ? V(0, model.joints[11].y / 100 - 0.055, 0.06) : V(0, model.height / 204, 0)
        if hand {
            guard let wrist = model.rig.globalMatrices(for: pose)?[10].columns.3 else { throw Failure.invalidPose }
            target = V(wrist.x, wrist.y - 8.0, wrist.z + 3.3) / 100
        }
        let handAngle = detail == .fingertips || (detail == nil && hand)
        let camera = simd_quatf(angle: yaw + (handAngle ? 0.97 : 0), axis: [0, 1, 0])
        var fov: Float = portrait || hand ? 0.45 : 0.585
        var offset: V = hand ? [0, 0.04, 0.82] : (portrait ? [0, 0.01, 0.94] : [0, 0.17, 3.65])
        if let detail { (target, offset, fov) = try closeUp(detail, pose: pose) }
        if let aim = shot.target {
            target = aim
            offset = shot.eyeOffset
            fov = 0.585
        } else if !hand && detail == nil && (scenario == .movement || scenario == .recovery || scenario == .interaction || scenario == .anatomy) {
            let translation = (pose.locals[0].translation - model.joints[0]) / 100
            target += V(translation.x, max(0, translation.y), translation.z)
        }
        if !shot.ensemble {
            target.y *= heightScale
            if portrait && !hand && detail == nil, let sculpt {
                let eye = model.joints[11]
                target.y += (sculpt.move(eye, hair: false).y - eye.y) * heightScale / 100
            }
        }
        let light = grazing ? CharacterLabLight.grazing : shot.light
        let position = target + (shot.ensemble ? offset : camera.act(offset))
        let back = simd_normalize(position - target)
        let right = simd_normalize(simd_cross(V(0, 1, 0), back))
        let orientation = simd_quatf(simd_float3x3(columns: (right, simd_cross(back, right), back)))
        guard let origin = WorldPosition(meters: .zero), let eye = WorldPosition(meters: SIMD3<Double>(position)),
            let rotation = SceneRenderOrientation(xyzw: orientation.vector),
            let lens = ScenePerspectiveProjection(
                verticalFieldOfViewRadians: fov,
                aspectRatio: aspect, nearPlaneMeters: 0.06, farPlaneMeters: shot.population ? 48 : 20),
            let key = SceneRenderDirectionalLight(
                directionTowardLight: light.key.direction, linearColor: light.key.color, intensity: light.key.intensity),
            let fill = SceneAtmosphere.Skylight(zenith: light.fill.sky, ground: light.fill.ground),
            let studio = SceneAtmosphere(
                linearHazeColor: [0.45,0.55,0.65], extinctionPerMeter: 0.046 * shot.wetness, wetness: shot.wetness,
                reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false, skylight: fill),
            let rim = SceneLocalLight(
                identifier: viewID, position: WorldPosition(meters: [1, 2, -0.8])!,
                linearColor: [0.67, 0.81, 1], intensity: 6, rangeMeters: 3),
            let lights = SceneLocalLightSet([rim])
        else { throw Failure.invalidCapture }
        inspectionCamera = (position, orientation, fov)
        let head = SceneCameraPose(position: eye, orientation: rotation)
        // Keep the seamless sweep behind the actor at every orbit angle.
        var visible = instances
        let sweep = simd_quatf(angle: shot.population ? yaw : yaw - 0.16 + (handAngle ? 0.97 : 0),
                               axis: [0, 1, 0])
        let sweepZ = shot.population ? Double(shot.target?.z ?? 0) : 0
        guard let facing = SceneRenderOrientation(xyzw: sweep.vector),
            let center = WorldPosition(meters: [0,0,sweepZ]),
            let stage = SceneRenderPose(position: center, orientation: facing,
                                        scale: shot.population ? V(5, 1, 10) : V(shot.sweepScale, 1, shot.sweepScale))
        else { throw Failure.invalidCapture }
        visible[visible.count - 1] = SceneRenderInstance(
            identifier: backdrop, entityIdentifier: backdrop, meshIdentifier: backdrop,
            previousPose: stage, currentPose: stage)
        let proportions = V(1, heightScale, 1)
        if heightScale != 1 && !shot.ensemble {
            // Keep contact props on the same vertical scale as the actor.
            for i in 0..<(visible.count - 1) {
                let item = visible[i]
                guard let placement = SceneRenderPose(position: origin, orientation: .identity,
                    scale: proportions * (i < model.bindings.count ? 0.01 : 1))
                else { throw Failure.invalidCapture }
                visible[i] = SceneRenderInstance(identifier: item.identifier, entityIdentifier: item.entityIdentifier,
                    meshIdentifier: item.meshIdentifier, previousPose: placement, currentPose: placement)
            }
        }
        if shot.ensemble {
            guard let location = WorldPosition(meters: SIMD3<Double>(shot.placement)),
                  let facing = SceneRenderOrientation(xyzw: simd_quatf(angle: shot.heading, axis: [0,1,0]).vector),
                  let transform = SceneRenderPose(position: location, orientation: facing, scale: proportions * 0.01)
            else { throw Failure.invalidCapture }
            for (i, part) in model.bindings.enumerated() {
                visible[i] = SceneRenderInstance(identifier: part.0, entityIdentifier: part.0, meshIdentifier: part.0,
                    previousPose: transform, currentPose: transform)
            }
        }
        if !shot.stage { visible.removeLast() }
        frameNumber &+= 1
        guard
            let view = SceneRenderView(
                identifier: viewID, previousCameraPose: head, currentCameraPose: head,
                projection: lens, worldOrigin: origin, maximumAxisOffsetMeters: 32, directionalLight: key),
            let snapshot = RenderSceneSnapshot(
                frameIdentifier: frameNumber, interpolationAlpha: 1,
                views: [view], instances: visible, budget: budget, localLights: lights,
                atmospheres: [viewID: studio])
        else { throw Failure.invalidCapture }
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let high = shot.ensemble ? sharedPass : samplingPass(texture)
        // A requested filter is an explicit lab check. Never report success on a direct fallback.
        guard high != nil || filter == .box || allowSingleSample else { throw SceneSnapshotRendererError.unavailable }
        samples = high == nil ? 1 : 4
        let stats = try renderer.encode(
            snapshot: snapshot, viewIdentifier: viewID, pass: high ?? pass, frame: frame,
            multipartPose: pose)
        guard stats.drawCalls == visible.count + model.bindings.count else { throw Failure.invalidCapture }
        submittedDraws = stats.drawCalls
        if last, let high {
            guard let source = high.colorAttachments[0].texture else { throw Failure.invalidCapture }
            try renderer.encodePortraitResolve(source: source, destination: texture,
                                               filter: filter, frame: frame)
            submittedDraws += 1
        }
        try finish(frame)
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw Failure.invalidCapture }
        gpuMS = frame.gpuStartTime > 0 && frame.gpuEndTime > frame.gpuStartTime
            ? (frame.gpuEndTime - frame.gpuStartTime) * 1000 : nil
    }

    func check(portrait: Bool, sequence: Bool, yaw: Float, hand: Bool = false, grazing: Bool = false,
               large: Bool = false, detail: Detail? = nil,
               filter: SceneSnapshotRenderer.PortraitResolveFilter = .box) throws {
        let w = Self.width * (large ? 2 : 1)
        let h = Self.height * (large ? 2 : 1)
        let bytes = w * h * 4
        func target(_ format: MTLPixelFormat) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: w, height: h, mipmapped: false)
            d.storageMode = .private
            d.usage = .renderTarget
            guard let image = renderer.device.makeTexture(descriptor: d) else { throw Failure.invalidCapture }
            return image
        }
        let pass = MTLRenderPassDescriptor()
        let color = try target(.bgra8Unorm_srgb)
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = try target(.depth32Float)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        guard let buffer = renderer.device.makeBuffer(length: bytes, options: .storageModeShared)
        else { throw Failure.invalidCapture }
        let floorError = try model.checkMotion()
        var start = Data()
        let ticks = sequence ? Array(0...96) : [0, 12, 19, 42, 68, 96]
        for tick in ticks {
            try draw(tick: tick, portrait: portrait, yaw: yaw, hand: hand, grazing: grazing,
                     detail: detail, filter: filter, pass: pass) { frame in
                try frame.withBlitCommandEncoder {
                    $0.copy(
                        from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                        sourceSize: MTLSize(width: w, height: h, depth: 1), to: buffer, destinationOffset: 0,
                        destinationBytesPerRow: w * 4, destinationBytesPerImage: bytes)
                }
            }
            let data = Data(bytes: buffer.contents(), count: bytes)
            if tick == 0 { start = data }
            if tick == 96 {
                guard start == data else { throw Failure.invalidCapture }
                break
            }
            guard tick == 0 || start != data else { throw Failure.invalidCapture }
            if sequence {
                try FileHandle.standardOutput.write(contentsOf: data)
            } else {
                let view = detail.map { "-" + $0.rawValue + "-" } ?? (hand ? "-hand-" : (portrait ? "-face-" : "-body-"))
                let light = grazing ? "-grazing" : ""
                let suffix = (filter == .gaussian ? "-gaussian" : "") + (lashCoverage ? "-lashes" : "")
                let name = model.name + (yaw < 0 ? "-profile" : "") + light + view + String(tick) + suffix
                try writeWeatherCaptures([(name, data)], width: w, height: h)
            }
        }
        if !sequence {
            let count = model.bindings.reduce(0) { $0 + $1.1.mesh.indices.count / 3 }
            let selected = (filter == .gaussian ? " filter=gaussian" : "") + (lashCoverage ? " coverage=lashes" : "")
            print(
                "\(model.name) \(renderer.device.name) heightCM=\(model.height) parts=\(model.bindings.count) triangles=\(count) rendererBytes=\(renderer.logicalResourceByteCount) floorErrorCM=\(floorError) samples=\(samples)\(selected) loop=matched"
            )
        }
    }
}
