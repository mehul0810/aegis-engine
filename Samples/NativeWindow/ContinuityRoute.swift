import AegisAssets
import AegisCore
import AegisMetal
import AegisPhysics
import AppKit
import Metal
import QuartzCore
import simd
import os

/// A bounded visible route. The game owns its coordinate frame and collision scene.
@MainActor
final class ContinuityRoute {
    typealias Point = SIMD3<Double>
    static let base = WorldPosition(meters: [1e12, 0, -1e12])!
    static let boxID = SceneRenderIdentifier(rawValue: 103)!
    var mismatches = Set<String>()
    let rig: RouteRig
    let ground: RouteGround
    let assets: RouteResidency
    let runtime: EngineRuntime
    private var soak: RouteSoak?
    var renderer: SceneSnapshotRenderer
    var targets: SceneSnapshotRenderTargetSet
    private let presentation: RoutePresentation?
    var presentationFailure: RoutePresentation.Failure? { presentation?.failure }
    var lastPresentedTime: Double? { presentation?.previous }
    var window: NSWindow? { presentation?.window }
    let width = 640, height = 360
    private(set) var frameOrigin = base
    private var collision: PhysicsWorld
    private var floor: PhysicsBody

    typealias Sector = WorldSectorGeneration<RouteResidency.Asset, WorldPosition, WalkabilityTile>
    private var active: Sector

    static func sector(_ asset: RouteResidency.Asset, index: Int, generation: UInt64) throws -> Sector {
        guard let origin = base.offset(by: [Double(index * 2), -1.25, -5.75]),
              let bounds = WorldSectorLocalBounds(minimum: [0, -1, -3], maximum: [2, 2, 3]),
              let navigation = WalkabilityTile(version: 1, width: 2, height: 1, walkable: [true, true]),
              let center = origin.offset(by: [1, -0.5, 0]) else { throw RenderError.resources }
        let manifest = try WorldSectorManifest(sectorID: UInt64(index), generationID: generation,
            origin: origin, localBounds: bounds, residentBytes: 4096)
        return try Sector(manifest: manifest, render: .init(manifest: manifest, payload: asset),
            collision: .init(manifest: manifest, payload: center),
            walkability: .init(manifest: manifest, payload: navigation))
    }

    static func lane(_ origin: WorldPosition, center position: WorldPosition? = nil) throws -> (PhysicsWorld, PhysicsBody) {
        guard let center = (position ?? base.offset(by: [1, -1.75, -5.75]))?.relative(to: origin, maximumAxisOffsetMeters: 16)
        else { throw RenderError.badCommand("Invalid route origin") }
        let world = try PhysicsWorld(maxBodies: 4)
        return (world, try world.createBox(position: center, halfExtent: [1.01, 0.5, 3], motion: .stationary))
    }

    func rebase(_ origin: WorldPosition) throws {
        let replacement = try Self.lane(origin, center: active.collision.payload)
        (collision, floor) = replacement
        frameOrigin = origin
    }

    init(visible: Bool, preview: Bool, runtime: EngineRuntime, lane: (PhysicsWorld, PhysicsBody),
         meshes: [SceneRenderMesh], assets: RouteResidency, sessionQueue: (any MTLCommandQueue)? = nil) throws {
        self.runtime = runtime
        (collision, floor) = lane
        guard let device = sessionQueue?.device ?? MTLCreateSystemDefaultDevice() else { throw RenderError.resources }
        rig = try RouteRig(base: Self.base, device: device, ledger: assets.ledger, sessionQueue: sessionQueue)
        ground = try RouteGround(base: Self.base)
        self.assets = assets
        guard let first = assets.required else { throw RouteResidency.Failure.missing }
        active = try Self.sector(first, index: 0, generation: 1)
        let floorMesh = active.render.payload.mesh
        var meshes = meshes
        meshes[0] = SceneRenderMesh(identifier: meshes[0].identifier, mesh: floorMesh)
        meshes += try RouteInterior.meshes(alternate: false)
        meshes += ground.meshes + rig.meshes
        if let sessionQueue {
            renderer = try SceneSnapshotRenderer(queue: sessionQueue, color: .bgra8Unorm_srgb,
                                                 meshes: meshes, budget: .standard.chargingUploadStaging(),
                                                 sharedBudget: assets.ledger)
        } else {
            renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                                 meshes: meshes, budget: .standard.chargingUploadStaging(),
                                                 sharedBudget: assets.ledger)
        }
        let pool = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: RouteResidency.limit,
                                                                sharedBudget: assets.ledger)
        targets = try SceneSnapshotRenderTargetSet(device: renderer.device, colorPixelFormat: .bgra8Unorm_srgb,
                                                    width: width, height: height, residencyBudget: pool)
        presentation = visible ? try RoutePresentation(device: device, width: width, height: height,
                                                       preview: preview) : nil
    }

    func scene(_ tick: Int, position: WorldPosition, origin: WorldPosition,
               renderID: SceneRenderIdentifier = ContinuityRoute.boxID, cut: Bool = false, hidingTile: Int? = nil, rigTick: Int? = nil, emitters: RouteInterior.Emitters? = nil, atmosphere: SceneAtmosphere? = nil) throws -> RenderSceneSnapshot {
        guard let source = SnapshotLabScene.makeSnapshot(aspectRatio: Float(width) / Float(height),
                frameIdentifier: UInt64(tick), elapsedSeconds: 0), let view = source.views.first,
              let eye = Self.base.offset(by: [cut ? 0.5 : 0, 1.5, 7.5]) else { throw RenderError.resources }
        let camera = SceneCameraPose(position: eye, orientation: view.currentCameraPose.orientation)
        guard let shifted = SceneRenderView(identifier: view.identifier, previousCameraPose: camera,
            currentCameraPose: camera, projection: view.projection, worldOrigin: origin,
            maximumAxisOffsetMeters: 32, visibilityMask: 1, directionalLight: view.directionalLight) else { throw RenderError.resources }
        let instances = try source.instances.map { item in
            let old = item.currentPose
            let point = item.entityIdentifier == Self.boxID ? position :
                (item.entityIdentifier.rawValue == 101 ? active.manifest.origin : Self.base.offset(by: old.position.meters))
            guard let point, let pose = SceneRenderPose(position: point, orientation: old.orientation, scale: old.scale)
            else { throw RenderError.resources }
            return SceneRenderInstance(identifier: item.identifier,
                entityIdentifier: item.entityIdentifier == Self.boxID ? renderID : item.entityIdentifier,
                meshIdentifier: item.meshIdentifier, previousPose: pose, currentPose: pose)
        }
        guard let result = RenderSceneSnapshot(frameIdentifier: UInt64(tick), interpolationAlpha: 1,
            views: [shifted], instances: instances + (try ground.instances(excluding: hidingTile))
                + [rig.instance(tick: rigTick ?? tick)] + (try RouteInterior.instances(base: Self.base)),
            budget: SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 8, maximumLogicalBytes: 65536)!,
            localLights: try emitters.map { try RouteInterior.lights(base: Self.base, mode: $0) },
            atmospheres: atmosphere.map { [view.identifier: $0] } ?? [:])
        else { throw RenderError.resources }
        if emitters == .all {
            guard let lights = result.lightsByView[view.identifier], lights.count == 32,
                  lights.enumerated().allSatisfy({ i, entry in
                      entry.light.identifier.rawValue == UInt64(200 + i) &&
                      (entry.light.spotCone == nil) == i.isMultiple(of: 2) &&
                      origin.offset(by: Point(entry.localPosition)) == entry.light.position
                  }) else { throw RenderError.badCommand("Emitter selection mismatch") }
        }
        return result
    }

    struct Selection {
        let index: SceneSnapshotCameraIndex
        let error: Float
        let triangles: Int
        let used: Bool
    }

    func draw(_ snapshot: RenderSceneSnapshot, display: Bool, scheduled: Bool = false,
              ready: (any MTLEvent)? = nil, selection: Selection? = nil,
              historyRow: RoutePixelHistory.Row? = nil, replay: ReplayReadback? = nil,
              probe: ReplayCaptureProfile? = nil) async throws -> Data {
        let timing = soak != nil || probe != nil
        let start = timing ? CACurrentMediaTime() : 0
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        if let ready { try frame.wait(for: ready, value: 1) }
        let width = targets.width, height = targets.height
        let pass = targets.makeRenderPassDescriptor()
        let stats = try scheduled
            ? renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID,
                                       renderTargets: targets, pass: pass, frame: frame)
            : renderer.encode(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID, pass: pass, frame: frame,
                              maximumProjectedErrorPixels: selection?.error, cameraFrustumCullingEnabled: selection != nil,
                              cameraIndex: selection?.index)
        if let selection {
            guard stats.usedCameraIndex == selection.used, stats.submittedTriangles == selection.triangles else {
                throw RenderError.badCommand("Room selection \(stats)")
            }
        }
        guard stats.submittedInstances == (selection == nil ? snapshot.instances.count : 1),
              stats.submittedLocalLights == (snapshot.lightsByView[SnapshotLabScene.viewID]?.count ?? 0)
        else { throw RenderError.resources }
        func finish() throws {
            try frame.submit()
            let submitted = timing ? CACurrentMediaTime() : 0
            try frame.waitUntilCompleted()
            try soak?.record(cpu: submitted - start, gpu: frame.gpuEndTime - frame.gpuStartTime)
            CATransaction.flush()
            guard frame.status == .completed else { throw RenderError.resources }
            if let probe {
                guard frame.gpuStartTime > 0, frame.gpuEndTime > frame.gpuStartTime else { throw RenderError.resources }
                try probe.completed(submission: submitted - start, gpuSeconds: frame.gpuEndTime - frame.gpuStartTime,
                                    device: renderer.device)
            }
        }
        if replay != nil || probe != nil {
            guard replay != nil, !display, !scheduled, historyRow == nil, ready == nil, selection == nil, soak == nil
            else { throw RenderError.resources }
            if probe?.capture == false {
                try finish()
                return Data()
            }
        }
        let bytes = width * height * 4
        if let row = historyRow {
            guard (0..<height).contains(row.y), row.bytes.count == width * 4 else { throw RenderError.resources }
        }
        // The upload occupies a disjoint tail after the complete image readback.
        let capacity = bytes + (historyRow?.bytes.count ?? 0)
        let charge = replay?.charge ?? ResourceResidencyEstimate(logicalByteCount: capacity, estimatedByteCount: capacity)!
        let readback = try replay?.lease ?? assets.ledger.admit(charge, to: .staging)
        defer { withExtendedLifetime(readback) {} }
        guard let buffer = replay?.buffer ?? renderer.device.makeBuffer(length: capacity, options: .storageModeShared),
              buffer.length >= capacity else { throw RenderError.resources }
        if replay != nil {
            // A missing blit cannot silently reuse an identical preceding frame.
            buffer.contents().assumingMemoryBound(to: UInt8.self).pointee ^= 0xff
        }
        let ticket = display ? try await presentation?.acquire(width: width, height: height) : nil
        guard !display || ticket != nil else { throw RenderError.badCommand("No drawable") }
        let resolved = scheduled ? try RouteResolveOutput(targets: targets, ledger: assets.ledger) : nil
        defer { withExtendedLifetime(resolved) {} }
        if let resolved {
            try renderer.encodeResolve(renderTargets: targets, to: resolved.texture, frame: frame)
        }
        let output = resolved?.texture ?? targets.colorTexture
        try frame.withBlitCommandEncoder { blit in
            if let row = historyRow {
                row.bytes.withUnsafeBytes { source in
                    buffer.contents().advanced(by: bytes).copyMemory(from: source.baseAddress!, byteCount: source.count)
                }
                blit.copy(from: buffer, sourceOffset: bytes, sourceBytesPerRow: width * 4, sourceBytesPerImage: width * 4,
                          sourceSize: .init(width: width, height: 1, depth: 1), to: output,
                          destinationSlice: 0, destinationLevel: 0, destinationOrigin: .init(x: 0, y: row.y, z: 0))
            }
            let size = MTLSize(width: width, height: height, depth: 1)
            if let ticket {
                blit.copy(from: output, to: ticket.drawable.texture)
            }
            // Compare the actual drawable contents before scheduling presentation.
            blit.copy(from: ticket?.drawable.texture ?? output, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                      sourceSize: size, to: buffer, destinationOffset: 0, destinationBytesPerRow: width * 4,
                      destinationBytesPerImage: bytes)
        }
        if let ticket { try frame.present(ticket.drawable) }
        guard try assets.ledger.transition(readback, to: .inFlightRetirement, estimate: charge)
        else { throw RouteResidency.Failure.leak }
        try finish()
        if replay != nil {
            guard try assets.ledger.transition(readback, to: .staging, estimate: charge)
            else { throw RouteResidency.Failure.leak }
        }
        if let ticket { try await presentation?.confirm(ticket) }
        return Data(bytes: buffer.contents(), count: bytes)
    }

    /// Re-establish the same support and draw invariants on both sides of a restart.
    private func checkedScene(_ tick: Int, entity: RouteEntity, crossings: Int) throws
        -> (RenderSceneSnapshot, WorldPosition, Bool) {
        let point = entity.position
        let x = point.meters.x - Self.base.meters.x
        let cell = Int(x) - Int(active.manifest.sectorID) * 2
        guard active.manifest.contains(point), active.manifest.generationID == UInt64(crossings + 1),
              active.render.payload === assets.required,
              case .path = active.walkability.payload.route(from: [0, 0], to: [cell, 0], maximumExpansions: 2),
              let local = point.relative(to: frameOrigin, maximumAxisOffsetMeters: 16),
              frameOrigin.offset(by: Point(local)) == point,
              let hit = try collision.raycast(from: local, displacement: [0, -2, 0]),
              hit.body == floor, abs(hit.position.y + 1.25) <= 0.001,
              let worldHit = frameOrigin.offset(by: Point(hit.position)),
              simd_distance(worldHit.meters, point.meters - [0, 0.875, 0]) <= 0.001
        else { throw RenderError.badCommand("Collision origin mismatch") }
        try ground.check(worldHit)
        guard let renderID = entity.renderID else { throw RenderError.resources }
        let cut = (12...20).contains(tick)
        let snapshot = try scene(tick, position: point, origin: frameOrigin, renderID: renderID, cut: cut)
        guard let lane = snapshot.instances.first(where: { $0.entityIdentifier.rawValue == 101 }),
              lane.currentPose.position == active.manifest.origin,
              lane.currentPose.position.offset(by: [1, -0.5, 0]) == active.collision.payload,
              point.meters.x - lane.currentPose.position.meters.x == x.truncatingRemainder(dividingBy: 2)
        else { throw RenderError.badCommand("Sector alignment mismatch") }
        guard snapshot.instances.filter({ $0.entityIdentifier == Self.boxID && $0.currentPose.position == point }).count == 1
        else { throw RenderError.resources }
        return (snapshot, worldHit, cut)
    }

    private struct Progress {
        var reached: Bool
        var visited: UInt8?

        mutating func visit(_ x: Double) {
            reached = reached || x >= 3
            visited = visited.map { $0 | (1 << Int(x)) }
        }
    }

    private func checkpointState(at tick: Int, player: RouteEntity, progress: Progress) throws -> RouteCheckpoint {
        var state = RouteCheckpoint(tick: tick, player: player.position.meters,
                                    sector: active.manifest.sectorID, reached: progress.reached)
        if let visited = progress.visited {
            state.world = RouteWorldSave(actor: try player.capture(at: tick),
                                         generation: active.manifest.generationID, visitedCells: visited)
        }
        return state
    }

    private func restore(_ state: RouteCheckpoint) async throws {
        guard let position = WorldPosition(meters: state.player) else { throw RenderError.resources }
        let player = try RouteEntity(start: position, continuing: state.world == nil ? nil : state)
        if state.sector == 1 {
            guard let origin = Self.base.offset(by: [4, 0, 0]) else { throw RenderError.resources }
            let first = try scene(state.tick, position: player.position, origin: origin)
            try await switchSector(1, origin: origin, snapshot: first, corrupt: false)
        } else if let world = state.world, state.sector == 0 {
            // The initial session already owns the returned sector's mesh,
            // floor and origin. Restore its logical generation as a unit.
            active = try Self.sector(active.render.payload, index: 0, generation: world.generation)
        } else { throw CheckpointStore.Failure.invalid }

        var clock = FixedStepClock()
        var progress = Progress(reached: state.reached, visited: state.world?.visitedCells)
        for tick in state.tick...(state.tick + (state.world == nil ? 0 : 1)) {
            let successor = tick != state.tick
            if successor {
                guard try runtime.advance(clock: &clock, elapsedSeconds: 1.0 / 60).fixedSteps == 1 else {
                    throw RenderError.resources
                }
                _ = try await player.advance(tick, origin: frameOrigin, runtime: runtime)
                progress.visit(player.position.meters.x - Self.base.meters.x)
            }
            let observed = try checkpointState(at: tick, player: player, progress: progress)
            guard successor || observed == state else { throw CheckpointStore.Failure.invalid }
            // Each legacy bookmark was recorded immediately after one outbound crossing.
            let crossings = state.world == nil ? 1 : player.crossings
            let (restored, _, _) = try checkedScene(tick, entity: player, crossings: crossings)
            let pixels = try await draw(restored, display: false, scheduled: true)
            try observed.report(pixels, successor: successor)
        }
    }

    func traverse(checkpoint: RouteCheckpoint.Mode?, visual: RouteVisualCheck?, cycle: Int, fourK: Route4KCheck?) async throws {
        if case .restore(let state) = checkpoint {
            try await restore(state)
            return
        }
        var history = RoutePixelHistory()
        let motion = try RouteMotion(device: renderer.device)
        var saves: [(RouteCheckpoint, Data)] = []
        var comparison: RouteCheckpoint.Comparison?
        var writer: CheckpointWriter?
        if case .measure(let probe, let store) = checkpoint {
            comparison = probe
            if let store {
                let includeWorld = probe.includeWorld
                writer = try CheckpointWriter(store: store, runtime: runtime,
                    estimatedMemoryBytes: CheckpointWriter.minimumReservation,
                    validate: { bytes in
                        if includeWorld { _ = try RouteWorldSave.decode(bytes) }
                        else { _ = try RouteCheckpoint.decode(bytes) }
                    })
            }
        }
        var progress = Progress(reached: false, visited: comparison?.includeWorld == true ? 0 : nil)
        let saveTicks = comparison?.ticks ?? [8, 16]
        let observations = comparison?.observations ?? saveTicks
        let start = Self.base.offset(by: [1, -0.375, -5.75])!
        func sample(_ tick: Int) async throws -> Data {
            try await draw(scene(1, position: start, origin: Self.base, rigTick: tick), display: false)
        }
        let initial = try await sample(1), middle = try await sample(8), end = try await sample(16)
        guard initial != middle, middle != end, initial != end, try await sample(32) == initial else { throw RenderError.badCommand("Hidden rig") }
        var clock = FixedStepClock()
        var quality: RouteQuality?
        var crossings = 0
        var previous: Data?
        let entity = try RouteEntity(start: Self.base.offset(by: [1, -0.375, -5.75])!)
        for tick in 1...32 {
            guard try runtime.advance(clock: &clock, elapsedSeconds: 1.0 / 60).fixedSteps == 1 else { throw RenderError.resources }
            try await assets.updatePrefetch(runtime, tick: tick, next: 1 - Int(active.manifest.sectorID))
            guard active.render.payload === assets.required else { throw RouteResidency.Failure.leak }
            if tick == 8 {
                let prior = assets.ledger.snapshot.currentEstimatedByteCount
                let replacement = try SceneSnapshotRenderTargetSet(device: renderer.device, colorPixelFormat: .bgra8Unorm_srgb,
                    width: width, height: height, residencyBudget: targets.residencyBudget)
                guard assets.ledger.snapshot.currentEstimatedByteCount > prior else { throw RouteResidency.Failure.leak }
                try assets.capture("replace", replacement)
                targets = replacement
            }
            let point = try await entity.advance(tick, origin: frameOrigin, runtime: runtime).position
            let x = point.meters.x - Self.base.meters.x
            guard x == Double(min(tick, 32 - tick)) / 8 + 1 else { throw RenderError.resources }
            let origin = Self.base.offset(by: [x >= 2 ? 4 : 0, 0, 0])!
            if origin != frameOrigin {
                let before = frameOrigin
                do {
                    try rebase(Self.base.offset(by: [100, 0, 0])!)
                    throw RenderError.resources
                } catch RenderError.badCommand { }
                guard frameOrigin == before else { throw RenderError.resources }
                let snapshot = try scene(tick, position: point, origin: origin)
                let index = x >= 2 ? 1 : 0
                let last = active.manifest
                let pixels = try await draw(snapshot, display: false)
                do {
                    try await switchSector(index, origin: origin, snapshot: snapshot, corrupt: true)
                    throw RenderError.resources
                } catch StaticMeshPackError.malformed { }
                guard active.manifest == last, frameOrigin == before,
                      let probe = last.origin.offset(by: [1, 1, 0])?.relative(to: before, maximumAxisOffsetMeters: 16),
                      try collision.raycast(from: probe, displacement: [0, -2, 0])?.body == floor,
                      case .path = active.walkability.payload.route(from: [0, 0], to: [1, 0], maximumExpansions: 2),
                      try await draw(snapshot, display: false) == pixels else { throw RenderError.resources }
                try await switchSector(index, origin: origin, snapshot: snapshot, corrupt: false)
                crossings += 1
            }
            guard entity.crossings == crossings else { throw RenderError.resources }
            let (snapshot, worldHit, cut) = try checkedScene(tick, entity: entity, crossings: crossings)
            if tick == 8 {
                let lighting = try RouteLighting(device: renderer.device, snapshot: snapshot)
                try await lighting.exposure(presentation: presentation)
                try await lighting.shadows()
                if try await !lighting.skyBlend() { mismatches.insert("probe") }
            }
            var withoutCut: Data?
            if tick == 12 {
                let uncut = try await draw(scene(tick, position: point, origin: frameOrigin), display: false)
                withoutCut = uncut
                let changed = try await draw(snapshot, display: false)
                guard uncut != changed, snapshot.views[0].previousCameraPose == snapshot.views[0].currentCameraPose
                else { throw RenderError.badCommand("Camera cut pose or output mismatch") }
            }
            if tick == 21 { quality = try RouteQuality(device: renderer.device, ledger: assets.ledger) }
            if [21, 22, 27, 28].contains(tick) {
                guard let width = try quality?.extent(device: renderer.device, ledger: assets.ledger, load: tick == 22),
                      width == ((22...27).contains(tick) ? 512 : 640) else {
                    throw RenderError.badCommand("Unexpected quality transition")
                }
                if targets.width != width {
                    let retainedBytes = targets.residencyBudget.reservedByteCount - targets.allocatedByteCount
                    try await resize(snapshot, width: width, height: width * 9 / 16)
                    try await assets.captureResumed(targets, retainedBytes: retainedBytes)
                }
            }
            let reference = try await draw(scene(tick, position: point, origin: Self.base, cut: cut), display: false)
            try fourK?.check(snapshot, renderer: renderer, cycle: cycle)
            let raw = try await draw(snapshot, display: false, scheduled: true)
            guard reference == raw, raw != previous else { throw RenderError.badCommand("Pixel discontinuity at \(tick)") }
            try visual?.inspect(tick: tick, width: targets.width, height: targets.height, pixels: raw,
                                changed: withoutCut, cycle: cycle)
            guard let background = RenderSceneSnapshot(frameIdentifier: snapshot.frameIdentifier,
                interpolationAlpha: 1, views: snapshot.views,
                instances: snapshot.instances.filter { $0.entityIdentifier != Self.boxID },
                budget: SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 8, maximumLogicalBytes: 65536)!)
            else { throw RenderError.resources }
            let emptyLane = try await draw(background, display: false, scheduled: true)
            let row = try history.consume(snapshot, width: targets.width, height: targets.height,
                                image: raw, background: emptyLane, cut: cut)
            var expected = raw
            if let row {
                let start = row.y * targets.width * 4
                expected.replaceSubrange(start..<(start + row.bytes.count), with: row.bytes)
            }
            guard try await draw(snapshot, display: window != nil, scheduled: true, historyRow: row) == expected
            else { throw RenderError.badCommand("Motion output mismatch") }
            try comparison?.nextFrame(tick: tick, display: presentation)
            // Isolate deformation from entity motion and camera changes in the same frame.
            if tick == 8 || tick == 16 || tick == 32 {
                let rest = try scene(tick, position: point, origin: frameOrigin, cut: cut, rigTick: 1)
                let control = try await draw(rest, display: false)
                guard (control == raw) == (tick == 32) else {
                    throw RenderError.badCommand("Rig deformation or reset missing at tick \(tick)")
                }
            }
            try motion.step(snapshot, cut: cut)
            if [1, 8, 16, 25, 32].contains(tick) {
                try await weather(tick: tick, position: point, hit: worldHit, sector: active.manifest)
            }
            if [8, 12, 21, 25].contains(tick) {
                let lit = try scene(tick, position: point, origin: frameOrigin, cut: cut, emitters: .all)
                let full = try await draw(lit, display: window != nil, scheduled: true)
                let anchor = try scene(tick, position: point, origin: Self.base, cut: cut, emitters: .all)
                let control = try await draw(anchor, display: false)
                guard try await draw(lit, display: false) == full else { throw RenderError.resources }
                if full != control {
                    mismatches.insert("lights")
                    let deltas = zip(full, control).compactMap { $0 == $1 ? nil : abs(Int($0) - Int($1)) }
                    print("Local-light parity failed", tick, deltas.count, "maximum code difference", deltas.max() ?? 0)
                }
                guard try RouteInterior.lights(base: Self.base, mode: .overflow)
                    .selected(in: snapshot.views[0], maximumLights: 32) == nil else { throw RenderError.resources }
                for mode in [RouteInterior.Emitters.point, .spot] {
                    let partial = try scene(tick, position: point, origin: frameOrigin, cut: cut, emitters: mode)
                    guard try await draw(partial, display: false) != full else { throw RenderError.resources }
                }
            }
            if tick == 8 || tick == 25 {
                for i in ground.tiles.indices {
                    let omitted = try scene(tick, position: point, origin: frameOrigin, hidingTile: i)
                    guard try await draw(omitted, display: false) != raw
                    else { throw RenderError.badCommand("Invisible ground tile") }
                }
            }
            if checkpoint != nil {
                progress.visit(x)
                if observations.contains(tick) {
                    let state = try checkpointState(at: tick, player: entity, progress: progress)
                    saves.append((state, raw))
                    if saveTicks.contains(tick) { try comparison?.begin(state, writer: writer, display: presentation) }
                }
            }
            previous = raw
        }
        try assets.verifyPressure()
        try presentation?.verifySnapshotRoute()
        try history.verify()
        try motion.verify()
        try await comparison?.finish(saves, saving: writer != nil)
        if case .record(let store) = checkpoint {
            for (state, pixels) in saves {
                try store.save(state.sortedJSON(), validate: { _ = try RouteCheckpoint.decode($0) })
                try state.report(pixels)
            }
        }
        guard crossings == 2, entity.crossings == crossings, frameOrigin == Self.base else { throw RenderError.resources }
        guard try runtime.advance(clock: &clock, elapsedSeconds: 1.0 / 120).interpolationAlpha > 0
        else { throw RenderError.resources }
        try runtime.resetClock(&clock)
        guard clock.interpolationAlpha == 0, previous == initial else { throw RenderError.resources }
        print("32 \(window == nil ? "offscreen" : "presented") ticks, 2 crossings, 2 invalid origins rejected, exact reference pixels")
    }

    static func compareAutosave(preview: Bool, includeWorld: Bool = false) async throws {
        guard case .record(let store) = try RouteCheckpoint.Mode.open(record: true) else { throw RenderError.resources }
        let probe = RouteCheckpoint.Comparison(includeWorld: includeWorld)
        try await sessions(visible: preview, preview: preview, checkpoint: .measure(probe, nil))
        try await sessions(visible: preview, preview: preview, checkpoint: .measure(probe, store))
        try probe.report(visible: preview)
    }

    static func run(room: URL? = nil, preview: Bool = false) throws {
        try withApplication(preview: preview) {
            try await sessions(visible: true, preview: preview, room: room)
        }
    }

    static func withApplication(preview: Bool, operation: @escaping @MainActor () async throws -> Void) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(preview ? .accessory : .regular)
        var result: Result<Void, Error>?
        Task { @MainActor in
            do {
                try await operation()
                result = .success(())
            } catch { result = .failure(error) }
            app.stop(nil)
            if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                app.postEvent(event, atStart: true)
            }
        }
        app.run()
        guard let result else { throw RenderError.resources }
        try result.get()
    }
}

extension ContinuityRoute {
    private enum StartupFault: Error { case injected }

    static func sessions(visible: Bool, preview: Bool = false, checkpoint: RouteCheckpoint.Mode? = nil, export: Bool = false,
                         room: URL? = nil, soak: RouteSoak? = nil, fourK: Route4KCheck? = nil,
                         observeSystemPressure: Bool = false) async throws {
        let visual = checkpoint == nil && room == nil ? try RouteVisualCheck(export: export) : nil
        var mismatches = Set<String>()
        let trace = !visible && checkpoint == nil && room == nil && soak == nil && fourK == nil
        let owner = RuntimeSession<ContinuityRoute>()
        for cycle in 0..<(checkpoint == nil && room == nil ? 2 : 1) {
            let started = CACurrentMediaTime()
            let lane = OSAllocatedUnfairLock<(PhysicsWorld, PhysicsBody)?>(initialState: nil)
            let meshes = OSAllocatedUnfairLock<[SceneRenderMesh]?>(initialState: nil)
            let history = OSAllocatedUnfairLock(initialState: [String]())
            let graph = ["world", "scene", "display"].enumerated().map { i, id in
                EngineSubsystem(identifier: id, dependencies: i == 0 ? [] : [i == 1 ? "world" : "scene"],
                    start: {
                        if i == 0 {
                            let value = try MainActor.assumeIsolated { try Self.lane(Self.base) }
                            lane.withLock { $0 = value }
                        } else if i == 1 {
                            let value = try MainActor.assumeIsolated { try SnapshotLabScene.makeMeshes() }
                            meshes.withLock { $0 = value }
                        }
                        let first = history.withLock { events in
                            events.append("+" + id)
                            return events.count == 3
                        }
                        if first { throw StartupFault.injected }
                    }, stop: {
                        if i == 1 { meshes.withLock { $0 = nil } }
                        if i == 0 { lane.withLock { $0 = nil } }
                        history.withLock { $0.append("-" + id) }
                    })
            }
            let runtime = try EngineRuntime(configuration: .nativeLab, subsystems: graph,
                jobSystemConfiguration: EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 2))
            let order = ["+world", "+scene", "+display", "-display", "-scene", "-world"]
            do {
                try runtime.start()
                throw RenderError.resources
            } catch let fault as EngineSubsystemStartFailure where fault.underlyingError is StartupFault { }
            guard history.withLock({ $0 }) == order, lane.withLock({ $0 == nil }),
                  meshes.withLock({ $0 == nil }), runtime.state == .created else { throw RenderError.resources }
            try runtime.start()
            var failure: Error?
            var ledger: ResourceResidencyBudget?
            var pending: SceneSnapshotFrame?
            var retained: EngineResourceHandle<SceneSnapshotRenderTargetSet>?
            do {
                let residency = RouteResidency(trace: trace)
                try await residency.load(runtime: runtime, observeSystem: visible || observeSystemPressure)
                let route = try owner.start {
                    guard let collision = lane.withLock({ $0 }), let assets = meshes.withLock({ $0 })
                    else { throw RenderError.resources }
                    return try ContinuityRoute(visible: visible, preview: preview, runtime: runtime, lane: collision, meshes: assets, assets: residency)
                }
                route.soak = soak
                ledger = route.assets.ledger
                print("Setup including rollback ms", (CACurrentMediaTime() - started) * 1000)
                do {
                    try owner.start { route }
                    throw RenderError.resources
                } catch RuntimeSession<ContinuityRoute>.StartError.busy(.running) { }
                retained = try runtime.retainResource(route.targets)
                if let room { try await RoomRoute(host: route).run(pack: room) }
                else {
                    try await route.presentation?.clearBeforeTraversal(
                        renderer: route.renderer, width: route.width, height: route.height)
                    try await route.traverse(checkpoint: checkpoint, visual: visual, cycle: cycle, fourK: fourK)
                }
                mismatches.formUnion(route.mismatches)
                let frame = try route.renderer.beginFrame()
                guard let fence = route.renderer.device.makeSharedEvent() else { throw RenderError.resources }
                defer { fence.signaledValue = 1 }
                try frame.wait(for: fence, value: 1)
                let snapshot = try route.scene(33, position: Self.base.offset(by: [1, -0.375, -5.75])!, origin: Self.base)
                _ = try route.renderer.encode(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID,
                                             pass: route.targets.makeRenderPassDescriptor(), frame: frame)
                try frame.submit()
                pending = frame
                let gate = OSAllocatedUnfairLock(initialState: (started: false, release: false))
                defer { gate.withLock { $0.release = true } }
                _ = try runtime.submitJob {
                    gate.withLock { $0.started = true }
                    let deadline = ContinuousClock.now + .seconds(3)
                    while !gate.withLock({ $0.release }), ContinuousClock.now < deadline { await Task.yield() }
                }
                for _ in 0..<200 where !gate.withLock({ $0.started }) {
                    try await Task.sleep(for: .milliseconds(2))
                }
                guard gate.withLock({ $0.started }), frame.status != .completed,
                      await runtime.shutdownAndDrain(timeout: 0.01) == .timedOut(runningJobCount: 1),
                      !runtime.shutdown().completed, runtime.ownedResourceCount == 1
                else { throw RenderError.badCommand("Early route retirement") }
            } catch { failure = error }
            let stopTime = CACurrentMediaTime()
            runtime.stopAdmission()
            try pending?.waitUntilCompleted()
            guard await runtime.shutdownAndDrain(timeout: 5) == .drained, runtime.shutdown().completed else {
                throw RenderError.badCommand("Route drain incomplete")
            }
            owner.stop { $0.window?.close() }
            print("Host drain and shutdown ms", (CACurrentMediaTime() - stopTime) * 1000)
            if let failure { throw failure }
            guard retained?.resource == nil, pending?.status == .completed, owner.phase == .idle, runtime.state == .stopped,
                  lane.withLock({ $0 == nil }), meshes.withLock({ $0 == nil }),
                  runtime.ownedResourceCount == 0, runtime.jobMetrics?.runningJobCount == 0,
                  runtime.jobMetrics?.reservedMemoryBytes == 0, runtime.jobMetrics?.queuedJobCount == 0,
                  history.withLock({ $0 }) == order + order else { throw RenderError.resources }
            pending = nil
            guard let ledger else { throw RouteResidency.Failure.missing }
            guard let end = try await ledger.waitForDrain(timeout: .milliseconds(500)) else {
                print("Drain timed out, outstanding leases", ledger.snapshot.liveLeaseCount)
                throw RouteResidency.Failure.leak
            }
            if trace { try RouteResidency.reportDrain(end) }
            print("Peak estimated bytes", end.peakEstimatedByteCount, "outstanding", end.liveLeaseCount)
            guard end.inFlightRetirement.peakEstimatedByteCount >= 640 * 360 * 4
            else { throw RouteResidency.Failure.leak }
            print("Session \(cycle + 1) rolled back, restarted, reset and drained")
        }
        try visual?.finish()
        if !mismatches.isEmpty {
            throw RenderError.badCommand("Unmatched lighting references: " + mismatches.sorted().joined(separator: ", "))
        }
    }
}

extension ContinuityRoute {
    /// Replace the immutable mesh table as a generation, never mutate buffers in use.
    func switchSector(_ index: Int, origin: WorldPosition, snapshot: RenderSceneSnapshot, corrupt: Bool) async throws {
        let candidate = try await assets.candidate(index, corrupt: corrupt, runtime: runtime)
        let next = try Self.sector(candidate, index: index, generation: active.manifest.generationID + 1)
        let lane = try Self.lane(origin, center: next.collision.payload)
        let asset = next.render.payload
        let priorScene = try await draw(snapshot, display: false)
        let wall = try RouteInterior.panel(40, in: snapshot)
        let companion = try RouteInterior.panel(41, in: snapshot)
        let before = try await draw(wall, display: false)
        let unchanged = try await draw(companion, display: false)
        guard let empty = RenderSceneSnapshot(frameIdentifier: snapshot.frameIdentifier, interpolationAlpha: 1,
            views: snapshot.views, instances: [],
            budget: SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 65536)!),
              try await draw(empty, display: false) != unchanged else { throw RenderError.resources }
        let bytes = targets.width * targets.height * 4
        let estimate = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: bytes)!
        let lease = try assets.ledger.admit(estimate, to: .inFlightRetirement)
        defer { withExtendedLifetime(lease) {} }
        guard let copy = renderer.device.makeBuffer(length: bytes, options: .storageModeShared)
        else { throw RenderError.resources }
        guard let event = renderer.device.makeSharedEvent()
        else { throw RenderError.resources }
        let old = try renderer.beginFrame()
        defer { old.abandon() }
        try old.wait(for: event, value: 1)
        _ = try renderer.encode(snapshot: wall, viewIdentifier: SnapshotLabScene.viewID,
                                pass: targets.makeRenderPassDescriptor(), frame: old)
        try old.withBlitCommandEncoder {
            $0.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                sourceSize: MTLSize(width: targets.width, height: targets.height, depth: 1),
                to: copy, destinationOffset: 0, destinationBytesPerRow: targets.width * 4, destinationBytesPerImage: bytes)
        }
        try old.submit()
        defer {
            if event.signaledValue == 0 {
                event.signaledValue = 1
                try? old.waitUntilCompleted()
            }
        }
        var meshes = try SnapshotLabScene.makeMeshes()
        meshes[0] = SceneRenderMesh(identifier: meshes[0].identifier, mesh: asset.mesh)
        meshes += try RouteInterior.meshes(alternate: index == 1)
        let replacement = try SceneSnapshotRenderer(device: renderer.device, color: .bgra8Unorm_srgb,
            meshes: meshes + ground.meshes + rig.meshes, budget: .standard.chargingUploadStaging(),
            sharedBudget: assets.ledger)
        guard old.status != .completed else { throw RenderError.resources }
        active = next
        frameOrigin = origin
        (collision, floor) = lane
        renderer = replacement
        assets.commit(asset)
        event.signaledValue = 1
        try old.waitUntilCompleted()
        guard old.status == .completed, Data(bytes: copy.contents(), count: bytes) == before,
              try await draw(wall, display: false) != before,
              try await draw(companion, display: false) == unchanged,
              try await draw(snapshot, display: false) != priorScene
        else { throw RenderError.badCommand("Mesh generation did not change output") }
    }
}

extension ContinuityRoute {
    func resize(_ scene: RenderSceneSnapshot, width: Int, height: Int) async throws {
        let prior = try await draw(scene, display: false, scheduled: true)
        let retained = targets.colorTexture
        let budget = targets.residencyBudget
        let current = assets.ledger.snapshot.currentEstimatedByteCount
        let charge = ResourceResidencyEstimate(logicalByteCount: 0,
                                               estimatedByteCount: RouteResidency.limit - current)!
        let pressure = try assets.ledger.admit(charge, to: .resident)
        let reserved = budget.reservedByteCount
        do {
            _ = try targets.resized(width: width, height: height)
            throw RenderError.badCommand("Shared target admission unexpectedly succeeded")
        } catch SceneSnapshotRenderTargetError.sharedResidencyBudgetExceeded { }
        guard assets.ledger.release(pressure), budget.reservedByteCount == reserved,
              assets.ledger.snapshot.currentEstimatedByteCount == current,
              targets.colorTexture === retained,
              try await draw(scene, display: window != nil, scheduled: true) == prior
        else { throw RenderError.badCommand("Denied resize changed the old view") }
        defer { withExtendedLifetime(retained) {} }
        try assets.capture("preserved", targets)
        print("Recovered denied resize", width, height, "retained bytes", reserved)
        guard let event = renderer.device.makeSharedEvent() else { throw RenderError.resources }
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        try frame.wait(for: event, value: 1)
        _ = try renderer.encodeScheduled(snapshot: scene, viewIdentifier: SnapshotLabScene.viewID,
            renderTargets: targets, pass: targets.makeRenderPassDescriptor(), frame: frame)
        let output = try RouteResolveOutput(targets: targets, ledger: assets.ledger)
        defer { withExtendedLifetime(output) {} }
        try renderer.encodeResolve(renderTargets: targets, to: output.texture, frame: frame)
        try frame.submit()
        defer {
            if event.signaledValue == 0 {
                event.signaledValue = 1
                try? frame.waitUntilCompleted()
            }
        }
        let before = targets.residencyBudget.reservedByteCount
        do {
            _ = try targets.resized(width: 0, height: height)
            throw RenderError.resources
        } catch SceneSnapshotRenderTargetError.invalidDimensions { }
        guard targets.residencyBudget.reservedByteCount == before else { throw RouteResidency.Failure.leak }
        let replacement = try targets.resized(width: width, height: height)
        guard frame.status != .completed, replacement.residencyBudget.reservedByteCount > before
        else { throw RenderError.badCommand("No resize overlap") }
        try assets.capture("overlap", replacement)
        targets = replacement
        event.signaledValue = 1
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw RenderError.resources }
    }
}
