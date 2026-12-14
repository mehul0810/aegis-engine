import AegisCore
import AegisMetal
import Metal
import simd

/// An axis-aligned view of the route makes the front plane and exposed wall
/// independently projectable. Only the registered rigid cube and wall participate.
@MainActor
final class RouteMotion {
    private let renderer: StreetRenderer
    private let targets: StreetOffscreenBindings
    private let vectors: RegisteredMeshMotionDiagnostic
    private let post: RouteResolve
    private let resolve: MixedTemporalResolve
    private let readback: any MTLBuffer
    private var previous: RegisteredMeshMotionDiagnostic.Frame?
    private var priorOrigin: WorldPosition?
    private var priorShift: Float = 0
    private var priorX: Float = 0
    private var priorCut = false
    private var exposed = 0, reused = 0, resets = 0
    private static let count = 640 * 360

    init(device: any MTLDevice) throws {
        let cube = try SnapshotLabScene.makeMeshes()[2].mesh
        let wall = try RouteInterior.meshes(alternate: false)[0].mesh
        guard let table = SceneMeshResourceTable([.init(handle: .init(rawValue: 1), mesh: cube),
                                                   .init(handle: .init(rawValue: 2), mesh: wall)]),
              let plan = OffscreenFramePlan(width: 640, height: 360, maximumBufferBytes: device.maxBufferLength,
                                             budgetBytes: 8 << 20, hdr: true),
              let buffer = device.makeBuffer(length: Self.count * 18, options: .storageModeShared)
        else { throw RenderError.resources }
        readback = buffer
        renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat, layout: RigLab.layout, meshTable: table)
        targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        vectors = try RegisteredMeshMotionDiagnostic(device: device, width: 640, height: 360)
        post = try RouteResolve(device: device)
        resolve = try MixedTemporalResolve(device: device, width: 640, height: 360, policy: .copy)
    }

    func step(_ snapshot: RenderSceneSnapshot, cut: Bool) throws {
        let origin = snapshot.views[0].worldOrigin
        let reset = priorOrigin != origin || priorCut != cut
        let eyeX: Float = cut ? 0.5 : 0
        let offset = Float(origin.meters.x - ContinuityRoute.base.meters.x)
        func placement(_ id: UInt64, handle: UInt16) throws -> BoxSceneSnapshot.MeshPlacement {
            guard let pose = snapshot.instances.first(where: { $0.entityIdentifier.rawValue == id })?.currentPose,
                  let p = pose.position.relative(to: origin, maximumAxisOffsetMeters: 32),
                  let instance = BoxSceneSnapshot.MeshPlacement(translation: p, uniformScale: pose.scale.x,
                        resource: .init(rawValue: handle), actorID: .init(rawValue: id)) else { throw RenderError.resources }
            return instance
        }
        let actor = try placement(103, handle: 1)
        // The unjittered step projects 3.145 pixels, outside the shader's
        // 1/8 pixel history window. Exercise both acceptance and rejection.
        let shift: Float = snapshot.frameIdentifier.isMultiple(of: 2) ? 0.0625 : 0.125
        let pass = targets.makeScenePass()
        pass.depthAttachment.texture = post.depth
        pass.depthAttachment.storeAction = .store
        guard let scene = BoxSceneSnapshot(eye: [eyeX - offset, -0.375, 7.5],
                target: [eyeX - offset, -0.375, -5.75], boxes: [],
                meshPlacements: [actor, try placement(140, handle: 2)]),
              let command = renderer.queue.makeCommandBuffer(), let hdr = targets.radiance,
              let frame = renderer.encodeRegisteredMeshMotion(snapshot: scene, pass: pass, command: command,
                  diagnostic: vectors, previous: reset ? nil : previous, rasterShiftPixels: [shift, 0]) else { throw RenderError.badCommand("Motion frame") }
        try resolve.encode(primary: hdr, motion: vectors.texture, shift: [shift, 0],
                           useHistory: frame.hasPreviousFrame, command: command)
        let deny = snapshot.frameIdentifier == 12
        try post.encode(raw: hdr, resolved: resolve.output, baseline: targets.output, command: command, deny: deny)
        guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.resources }
        for (texture, stride, start) in [(vectors.texture, 16, 0), (resolve.contribution, 2, Self.count * 16)] {
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                sourceSize: .init(width: 640, height: 360, depth: 1), to: readback, destinationOffset: start,
                destinationBytesPerRow: 640 * stride, destinationBytesPerImage: Self.count * stride)
        }
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed, frame.hasPreviousFrame != reset else { throw RenderError.resources }
        resolve.completed(producedHistory: true)
        let velocity = readback.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        let used = readback.contents().advanced(by: Self.count * 16).assumingMemoryBound(to: UInt16.self)
        try post.check(reset: reset, deny: deny, vectors: velocity, used: used, shift: shift)
        let x = actor.translation.x + offset - eyeX
        let focal = Float(180) / tan(Float.pi / 6)
        let scale = actor.uniformScale
        let front = focal / (13.25 - scale)
        if reset {
            guard !UnsafeBufferPointer(start: used, count: Self.count).contains(where: { $0 != 0 })
            else { throw RenderError.badCommand("Stale history") }
            resets += 1
        } else {
            let i = 174 * 640 + Int(320 + x * front)
            let v = velocity[i]
            let expected = (priorX - x) * front + priorShift - shift
            let eligible = abs(expected - expected.rounded()) <= 0.125
            guard v.z == 1, v.w == (eligible ? 1 : 0), abs(v.x - expected) <= 0.01, abs(v.y) <= 0.01
            else { throw RenderError.badCommand("Rigid vector at tick \(snapshot.frameIdentifier): \(v)") }
            reused += Int(used[i])
            let right = x < priorX
            let distance = right ? 13.25 - scale : 13.25 + scale
            let signedScale = right ? scale : -scale
            let old = 320 + priorShift + (priorX + signedScale) * focal / distance
            let new = 320 + shift + (x + signedScale) * focal / distance
            let edge = 180 * 640 + Int((old + new) * 0.5)
            guard used[edge] == 0, velocity[edge].w == 0 else {
                throw RenderError.badCommand("Exposed history at tick \(snapshot.frameIdentifier)")
            }
            exposed += 1
        }
        priorOrigin = origin
        priorCut = cut
        previous = frame
        priorShift = shift
        priorX = x
    }

    func verify() throws {
        try post.verify()
        print("Motion resets", resets, "exposed", exposed, "foreground reuse", reused)
        guard resets == 5, exposed == 27, reused > 0 else { throw RenderError.resources }
    }
}

/// A second, sparse consumer of the actual scheduled route pixels. Use a
/// matched no-actor draw to identify revealed background without estimating
/// visibility from motion alone. Preserve raw history to avoid recursive blending.
struct RoutePixelHistory {
    struct Row {
        let y: Int
        let bytes: [UInt8]
    }

    private struct Frame {
        let sample: SceneTemporalSample
        let image: Data
        let background: Data
        let actorX: Double
    }
    private var last: Frame?
    private var pairs = 0, resets = 0, revealed = 0, sampled = 0, changed = 0

    mutating func consume(_ scene: RenderSceneSnapshot, width: Int, height: Int,
                          image: Data, background: Data, cut: Bool) throws -> Row? {
        var result: Row?
        let view = scene.views[0]
        guard image.count == width * height * 4, image.count == background.count,
              let actor = scene.instances.first(where: { $0.entityIdentifier.rawValue == 103 }),
              let key = TemporalHistoryFrameKey(view: view.identifier, width: width, height: height,
                  worldOrigin: view.worldOrigin, cameraCutEpoch: cut ? 1 : 0),
              let point = SceneTemporalSample(frame: key,
                  surface: .init(instance: actor.identifier, generation: 1, primitive: 0),
                  view: view, instance: actor, alpha: scene.interpolationAlpha,
                  objectPoint: [0.25, 0, 1], jitter: .zero) else { throw RenderError.resources }
        let current = Frame(sample: point, image: image, background: background,
                            actorX: actor.currentPose.position.meters.x)
        let decision = TemporalHistoryContract.frameDecision(previous: last?.sample.frame, current: key)
        let motion = point.motion(from: last?.sample)
        let reset: TemporalHistoryResetReason?
        switch scene.frameIdentifier {
        case 1: reset = .initial
        case 8, 25: reset = .worldOriginChanged
        case 12, 21: reset = .cameraCut
        case 22, 28: reset = .resize
        default: reset = nil
        }
        if let reset {
            guard decision == .currentFrameOnly(reset), motion == nil else { throw RenderError.resources }
            resets += 1
        } else {
            guard let prior = last, decision == .framesCompatible, let motion else { throw RenderError.resources }
            // Independent pinhole projection, fixed pitch and front face of the sample cube.
            let depth = (7.5 + 5.75 - 0.86) * cos(0.13) + (1.5 + 0.375) * sin(0.13)
            let focal = Double(height) / (2 * tan(1.0472 / 2))
            let expected = (prior.actorX - current.actorX) * focal / depth
            guard abs(Double(motion.x) - expected) <= 0.01, abs(motion.y) <= 0.01 else {
                throw RenderError.badCommand("Live projection mismatch")
            }
            func covered(_ frame: Frame, _ index: Int) -> Bool {
                (0..<3).contains { frame.image[index + $0] != frame.background[index + $0] }
            }
            let x = Int(point.pixel.x), y = Int(point.pixel.y)
            let oldX = Int((Float(x) + motion.x).rounded())
            let index = (y * width + x) * 4, source = (y * width + oldX) * 4
            guard covered(current, index), covered(prior, source) else { throw RenderError.resources }
            // Resolve a short interior strip on the rigid front face. Compare
            // the nearest-tap blend with a separate pinhole-derived reference.
            // Outside the strip (including all exposed pixels) use current only.
            let referenceX = Int((Double(x) + expected).rounded())
            guard (4..<(width - 4)).contains(x), (4..<(width - 4)).contains(oldX),
                  (4..<(width - 4)).contains(referenceX) else { throw RenderError.resources }
            let row = y * width * 4
            var resolved = Array(image[row..<(row + width * 4)])
            for dx in -3...3 {
                let dst = index + dx * 4, src = source + dx * 4
                guard covered(current, dst), covered(prior, src) else { throw RenderError.resources }
                for channel in 0..<3 {
                    let now = Int(image[dst + channel])
                    let blended = (now + Int(prior.image[src + channel])) / 2
                    let oracle = row + (referenceX + dx) * 4 + channel
                    guard blended == (now + Int(prior.image[oracle])) / 2 else { throw RenderError.resources }
                    resolved[dst - row + channel] = UInt8(blended)
                    if blended != now { changed += 1 }
                }
            }
            let error = abs(Int(image[index + 1]) - Int(prior.image[source + 1]))
            guard error <= 16 else { throw RenderError.badCommand("Rigid colour residual") }
            sampled += 1
            var count = 0
            for column in 0..<width {
                let pixel = (y * width + column) * 4
                if covered(prior, pixel), !covered(current, pixel) {
                    // This pixel no longer belongs to the moving surface. Its
                    // previous colour must not be used as background history.
                    let choice = TemporalHistoryContract.sampleDecision(currentSurface: nil,
                        previousSurface: prior.sample.surface, reprojectedPreviousPixel: [Float(column) + 0.5, Float(y) + 0.5],
                        sampledPreviousPixelCenter: [Float(column) + 0.5, Float(y) + 0.5],
                        projectedPreviousDepth: point.depth, sampledPreviousDepth: prior.sample.depth,
                        width: width, height: height)
                    guard choice == .currentFrameOnly(.unsupportedCurrentSurface),
                          (0..<4).allSatisfy({ resolved[column * 4 + $0] == background[pixel + $0] })
                    else { throw RenderError.resources }
                    count += 1
                }
            }
            guard count > 0 else { throw RenderError.badCommand("No revealed lane pixels") }
            result = Row(y: y, bytes: resolved)
            revealed += count
            pairs += 1
        }
        last = current
        return result
    }

    func verify() throws {
        print("Live snapshot motion", pairs, "sampled", sampled, "revealed", revealed, "resets", resets, "blended channels", changed)
        guard pairs == 25, sampled == pairs, resets == 7, revealed >= pairs, changed > 0 else { throw RenderError.resources }
    }
}
