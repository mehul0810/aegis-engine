import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import CryptoKit
import Darwin
import Dispatch
import Foundation
import Metal
import QuartzCore

/// A synthetic one-lane route. Collision and objective rules belong to this sample.
@MainActor
final class SectorRoute {
    private typealias Window = WorldSectorWindow<Int, SectorRouteMesh>
    private typealias Activation = WorldSectorActivation<SceneMeshResourceTable.Handle, ClosedRange<Double>, WalkabilityTile>
    private var activeSector: Activation.Snapshot?
    private static let tile = SceneMeshResourceTable.Handle(rawValue: 1)
    private static let handleBytes = MemoryLayout<SceneMeshResourceTable.Handle>.stride
    private static let tileReservationBytes = 512
    private static let mappedSectorReservationBytes = 320 * 1024
    // A caller estimate for each read and decode. This does not measure or cap allocations.
    private nonisolated static let estimatedDecodePeakBytes = 64 * 1024 * 1024
    private nonisolated static let sectorWidth = 8.0
    private nonisolated static let collisionLimit = 21.5

    static let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                                     playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])

    private let table: SceneMeshResourceTable
    private let origin: WorldPosition
    private var window: Window
    private var distance = 1.0
    private var complete = false
    private let asyncLoads: AsyncSectorRouteLoads?
    private var lastReadyRevision: Int?
    private var asyncRequestedSector: Int?
    private var resetPending = false
    private let sectorBytes: Int
    private let mappedGoalSector: Bool
    private let twoCellStorefront: Bool
    private var installedMeshes: Set<SceneMeshResourceTable.Handle>?
    private var installedRevision = 0
    private var lastInstalledRevision = 0

    private struct Checkpoint: Encodable {
        let distanceMeters: Double
        let sector: Int
        let residentSectors: Int
        let complete: Bool
    }

    init(bootMesh: SceneMesh? = nil, mappedGoalSector: Bool = false, twoCellStorefront: Bool = false,
         asyncLoad: AsyncSectorRouteLoads.Stream.Load? = nil) throws {
        let floor = try bootMesh ?? Self.sharedFloor()
        self.mappedGoalSector = mappedGoalSector
        self.twoCellStorefront = twoCellStorefront
        sectorBytes = mappedGoalSector ? Self.mappedSectorReservationBytes
            : (bootMesh == nil ? Self.handleBytes : Self.tileReservationBytes)
        if bootMesh != nil { installedMeshes = [Self.tile] }
        guard let table = SceneMeshResourceTable([.init(handle: Self.tile, mesh: floor)]),
              let origin = WorldPosition(meters: [1e12, 0, 1e12]),
              let window = Window(maximumSectors: 3, maximumSectorBytes: sectorBytes,
                                  maximumResidentBytes: 3 * sectorBytes)
        else { throw RenderError.resources }
        self.table = table
        self.origin = origin
        self.window = window
        if let asyncLoad {
            guard let loads = AsyncSectorRouteLoads(sectorBytes: sectorBytes, streamedGeometry: bootMesh != nil,
                                                   load: asyncLoad) else {
                throw RenderError.resources
            }
            asyncLoads = loads
        } else {
            asyncLoads = nil
        }
    }

    private static func sharedFloor() throws -> SceneMesh {
        let normal: SIMD3<Float> = [0, 1, 0]
        let positions: [SIMD3<Float>] = [[0, 0, -3], [0, 0, 3], [8, 0, 3], [8, 0, -3]]
        let vertices = positions.map { SceneMesh.Vertex(position: $0, normal: normal) }
        guard let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8),
              let mesh = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                                   linearColor: [0.15, 0.25, 0.21], metallicRoughness: factors) else {
            throw RenderError.resources
        }
        return mesh
    }

    private nonisolated static func streamedHandle(for sector: Int) -> SceneMeshResourceTable.Handle {
        .init(rawValue: UInt16(sector + 1))
    }

    private enum SectorAssetError: Error, Equatable {
        case missingPack(Int), reservationExceeded(Int)
    }

    private nonisolated static func loadPack(sector: Int, url: URL?, reservedBytes: Int,
                                             decodeBudget: ResourceResidencyBudget? = nil) throws -> SceneMesh {
        guard let url else { throw SectorAssetError.missingPack(sector) }
        let mesh: SceneMesh
        if let decodeBudget {
            mesh = try StaticMeshPack.read(from: url, decodeBudget: decodeBudget,
                                           estimatedDecodePeakBytes: estimatedDecodePeakBytes)
        } else {
            mesh = try StaticMeshPack.read(from: url)
        }
        guard SceneMeshResourceTable.logicalBytes(for: mesh) <= reservedBytes else {
            throw SectorAssetError.reservationExceeded(sector)
        }
        return mesh
    }

    private static func packURL(for sector: Int) throws -> URL? {
        try demoResources.require().url(forResource: "sector-\(sector)", withExtension: "mesh.json", subdirectory: "SectorFixtures")
    }

    static func asyncRoute(streamedGeometry: Bool = false, mappedGoalPack: URL? = nil,
                           twoCellStorefront: Bool = false) throws -> SectorRoute {
        let tile = Self.tile
        // Two concurrent loader jobs share a separate budget for temporary decode work.
        // Sector window reservations continue to own the returned resident payloads.
        let decodeBudget: ResourceResidencyBudget?
        if streamedGeometry {
            guard let limits = ResourceResidencyBudgetLimits(
                maximumDecodePeakEstimatedBytes: 2 * estimatedDecodePeakBytes,
                maximumStagingEstimatedBytes: 0, maximumResidentEstimatedBytes: 0,
                maximumInFlightRetirementEstimatedBytes: 0,
                maximumTotalEstimatedBytes: 2 * estimatedDecodePeakBytes,
                maximumTotalLogicalBytes: 0, maximumLiveLeaseCount: 2) else { throw RenderError.resources }
            decodeBudget = ResourceResidencyBudget(limits: limits)
        } else {
            decodeBudget = nil
        }
        var sectorFiles = streamedGeometry ? try (0...2).map { try packURL(for: $0) } : []
        if let mappedGoalPack {
            guard streamedGeometry else { throw RenderError.resources }
            do {
                _ = try loadPack(sector: 2, url: mappedGoalPack, reservedBytes: mappedSectorReservationBytes,
                                 decodeBudget: decodeBudget)
            } catch {
                throw RenderError.badCommand("Invalid goal sector pack: \(error)")
            }
            sectorFiles[2] = mappedGoalPack
            if twoCellStorefront { sectorFiles[1] = mappedGoalPack }
        }
        let files = sectorFiles
        let bootMesh = streamedGeometry ? try loadPack(sector: 0, url: files[0],
                                                       reservedBytes: Self.tileReservationBytes,
                                                       decodeBudget: decodeBudget) : nil
        let route = try SectorRoute(bootMesh: bootMesh, mappedGoalSector: mappedGoalPack != nil,
                                    twoCellStorefront: twoCellStorefront) { request in
            guard streamedGeometry else { return SectorRouteMesh(handle: tile) }
            guard files.indices.contains(request.id) else { throw SectorAssetError.missingPack(request.id) }
            let mesh = try Self.loadPack(sector: request.id, url: files[request.id],
                                         reservedBytes: request.residentBytes, decodeBudget: decodeBudget)
            return try Self.loadedLane(request, mesh: mesh)
        }
        guard let initial = try route.requests(around: route.sector).first else { throw RenderError.resources }
        let payload = try bootMesh.map { try Self.loadedLane(initial, mesh: $0) } ?? SectorRouteMesh(handle: tile)
        route.asyncLoads?.showInitial(initial, payload: payload)
        return route
    }

    private func prepareAsync() async throws {
        guard let asyncLoads else { return }
        try await asyncLoads.drain(requests(around: sector))
        guard asyncLoads.ready[sector] != nil else { throw RenderError.resources }
        asyncRequestedSector = sector
    }

    private var sector: Int { Int(distance / Self.sectorWidth) }

    private var checkpoint: Checkpoint {
        .init(distanceMeters: distance, sector: sector, residentSectors: asyncLoads?.ready.count ?? window.residentCount, complete: complete)
    }

    private func requests(around sector: Int) throws -> [Window.Request] {
        let active = max(0, sector - 1)...min(2, sector + 1)
        return try active.map { id in
            guard let start = origin.offset(by: [Double(id) * Self.sectorWidth, 0, 0]) else {
                throw RenderError.resources
            }
            return Window.Request(id: id, origin: start, residentBytes: sectorBytes)
        }
    }

    /// Assemble the bundled, immutable lane at load time, outside the frame callback.
    private nonisolated static func loadedLane(_ request: Window.Request, mesh: SceneMesh) throws -> SectorRouteMesh {
        let id = request.id
        guard (0...2).contains(id) else { throw RenderError.resources }
        let start = Double(id) * Self.sectorWidth
        let interval = max(0, 0.5 - start)...min(Self.sectorWidth, Self.collisionLimit - start)
        let cells = (0..<Int(Self.sectorWidth)).map { interval.contains(Double($0) + 0.5) }
        guard let bounds = WorldSectorLocalBounds(minimum: [0, -1, -3], maximum: [Self.sectorWidth, 3, 3]),
              let tile = WalkabilityTile(version: 1, width: cells.count, height: 1, walkable: cells)
        else { throw RenderError.resources }
        let manifest = try WorldSectorManifest(sectorID: UInt64(id), generationID: request.generationID,
                                               origin: request.origin, localBounds: bounds, residentBytes: request.residentBytes)
        let entry = SceneMeshResourceTable.Entry(handle: streamedHandle(for: id), mesh: mesh)
        let generation = try SectorRouteMesh.Lane(
            manifest: manifest, render: .init(manifest: manifest, payload: entry),
            collision: .init(manifest: manifest, payload: interval), walkability: .init(manifest: manifest, payload: tile)
        )
        return SectorRouteMesh(lane: generation)
    }

    private func prepareSector(at distance: Double) throws -> Activation.Snapshot {
        let id = Int(distance / Self.sectorWidth)
        guard let source = asyncLoads?.ready[id], installedMeshes?.contains(source.handle) == true,
              let loaded = source.lane else { throw RenderError.resources }
        if let activeSector, activeSector.generation.manifest == loaded.manifest,
           activeSector.generation.render.payload == source.handle { return activeSector }
        guard let request = try requests(around: id).first(where: { $0.id == id }) else { throw RenderError.resources }
        let identity = Activation.Stream.Request(id: UInt64(id), origin: request.origin,
                                                 residentBytes: request.residentBytes, generationID: request.generationID)
        guard let staged = try NativeStreetScene.prepareLoadedSector(
            loaded, for: identity, relativeTo: request.origin, maximumAxisOffsetMeters: Self.sectorWidth
        ) else { throw RenderError.resources }
        return staged
    }

    private func snapshot(distance: Double, complete: Bool, staged: Activation.Snapshot? = nil) throws -> BoxSceneSnapshot {
        let sector = Int(distance / Self.sectorWidth)
        let requests = try requests(around: sector)
        guard let player = origin.offset(by: [distance, 0, 0]),
              let frameOrigin = staged?.frameOrigin ?? origin.offset(by: [Double(sector) * Self.sectorWidth, 0, 0]),
              let local = player.relative(to: frameOrigin, maximumAxisOffsetMeters: 8)
        else { throw RenderError.resources }

        if asyncLoads == nil { try window.reconcile(requests) { _ in SectorRouteMesh(handle: Self.tile) } }
        let placements = try requests.compactMap { request -> BoxSceneSnapshot.MeshPlacement? in
            let loaded = asyncLoads == nil ? window.payload(for: request.id)?.handle : visibleMesh(for: request.id)
            let handle = request.id == sector ? staged?.generation.render.payload ?? loaded : loaded
            guard let handle else { return nil }
            guard let offset = request.origin.relative(to: frameOrigin, maximumAxisOffsetMeters: 8) else {
                throw RenderError.resources
            }
            let fixtureOffset: SIMD3<Float> = mappedGoalSector && (request.id == 2 || (twoCellStorefront && request.id == 1))
                ? [4, 0, -2] : .zero
            guard let placement = BoxSceneSnapshot.MeshPlacement(translation: offset - local + fixtureOffset,
                                                                 resource: handle) else { throw RenderError.resources }
            return placement
        }
        let endPosition = Float(Self.collisionLimit + 0.5 - distance)
        let goalPosition = Float(18 - distance)
        let beaconColor: SIMD3<Float> = complete ? [0.06, 0.85, 0.2] : [0.9, 0.45, 0.05]
        guard let beacon = BoxSceneSnapshot.Box(center: [goalPosition, 0.5, -1], size: [0.5, 1, 0.5],
                                                linearColor: beaconColor),
              let wall = BoxSceneSnapshot.Box(center: [endPosition, 1, 0], size: [0.5, 2, 4],
                                              linearColor: [0.65, 0.22, 0.17]),
              let view = BoxSceneSnapshot(eye: [0, 3, 5], target: [1, 0.5, 0],
                                          boxes: [beacon, wall], meshPlacements: placements)
        else { throw RenderError.resources }
        return view
    }

    private func visibleMesh(for sector: Int) -> SceneMeshResourceTable.Handle? {
        guard let handle = asyncLoads?.ready[sector]?.handle, installedMeshes?.contains(handle) ?? true else { return nil }
        return handle
    }

    private func nextMeshChange(installed: Set<SceneMeshResourceTable.Handle>, snapshot: BoxSceneSnapshot)
        -> NativeStreetScene.MeshStreaming.Change? {
        if installedMeshes != installed {
            installedMeshes = installed
            installedRevision &+= 1
        }
        let desired = Set(asyncLoads?.ready.values.map(\.handle) ?? [])
        let referenced = Set(snapshot.meshPlacements?.compactMap(\.resource) ?? [])
        let obsolete = installed.subtracting(desired).subtracting(referenced)
        if let handle = obsolete.min(by: { $0.rawValue < $1.rawValue }) { return .evict(handle) }
        if let handle = desired.subtracting(installed).min(by: { $0.rawValue < $1.rawValue }),
           let mesh = asyncLoads?.ready.values.first(where: { $0.handle == handle })?.mesh {
            return .add(.init(handle: handle, mesh: mesh))
        }
        return nil
    }

    private var meshBudgetBytes: Int { 4 * sectorBytes }

    private var adaptive: SectorFeedback?
    private var lastGrant: UInt64?

    private func offerPrefetch(_ sample: NativeStreetMeshStream.FrameCosts.Sample,
                               ledger: ResourceResidencyBudget) {
        guard let asyncLoads, let load = asyncLoads.takeSettlement(before: sample.startedAt) else { return }
        adaptive?.begin(settlingSince: load.start, elapsed: load.elapsed)
        adaptive?.recordUpdate(sample.updateNS)
        do {
            try adaptive?.complete(step: nil, gpuMS: sample.gpuMS, residency: ledger.snapshot)
        } catch { return }
        guard let decision = adaptive?.takeDecision(), sector != 1,
              let next = try? requests(around: 1).first(where: { $0.id == 2 - sector }) else { return }
        lastGrant = decision.plan.streamingAdmissionBytes
        asyncLoads.schedulePrefetch(next, decision: decision)
    }

    func scene(adaptivePrefetch: Bool = false) throws -> NativeStreetScene {
        if let asyncLoads, asyncLoads.ready[sector] == nil { throw RenderError.resources }
        let initial = try snapshot(distance: distance, complete: complete)
        lastReadyRevision = asyncLoads?.revision
        lastInstalledRevision = installedRevision
        let scene: NativeStreetScene?
        if installedMeshes == nil {
            scene = NativeStreetScene(meshTable: table, snapshot: initial) { [self] _, input in
                guard let step = propose(input), let view = try? snapshot(distance: step.distance, complete: step.complete)
                else { return nil }
                accept(step)
                return view
            }
        } else {
            // Mesh registrations and decoded sector windows have different lifetimes.
            // One synchronous upload can overlap the current and retiring generations.
            let stagingBytes = sectorBytes + SceneMeshResourceTable.mipLookupBytes
            guard let limits = ResourceResidencyBudgetLimits(
                maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: stagingBytes,
                maximumResidentEstimatedBytes: meshBudgetBytes,
                maximumInFlightRetirementEstimatedBytes: meshBudgetBytes,
                maximumTotalEstimatedBytes: meshBudgetBytes + stagingBytes, maximumTotalLogicalBytes: meshBudgetBytes,
                maximumLiveLeaseCount: 2 * SceneMeshResourceTable.maximumEntries + 1) else { throw RenderError.resources }
            let budget = ResourceResidencyBudget(limits: limits)
            let costs = adaptivePrefetch ? NativeStreetMeshStream.FrameCosts() : nil
            if adaptivePrefetch {
                adaptive = try SectorFeedback(ledger: budget, tileBytes: UInt64(sectorBytes))
                asyncLoads?.measuresSettlement = true
            }
            let streaming = NativeStreetScene.MeshStreaming(
                budgetBytes: meshBudgetBytes, residencyBudget: budget, frameCosts: costs
            ) { [self] installed, snapshot in
                if let sample = costs?.take() { offerPrefetch(sample, ledger: budget) }
                return nextMeshChange(installed: installed, snapshot: snapshot)
            }
            scene = NativeStreetScene(meshTable: table.withUploadBudget(budget), snapshot: initial, sectorStreaming: streaming) { [self] input in
                guard let step = propose(input), let staged = try? prepareSector(at: step.distance) else { return nil }
                let start = Double(staged.generation.manifest.sectorID) * Self.sectorWidth
                let local = step.distance - start
                guard staged.generation.collision.payload.contains(local) else { return nil }
                if activeSector !== staged || Int(distance - start) != Int(local) {
                    let from = resetPending ? Int(local) : min(Int(Self.sectorWidth) - 1, max(0, Int(distance - start)))
                    guard case .path = staged.generation.walkability.payload.route(
                        from: [from, 0], to: [Int(local), 0], maximumExpansions: UInt(Self.sectorWidth)
                    ) else { return nil }
                }
                guard let view = try? snapshot(distance: step.distance, complete: step.complete, staged: staged) else { return nil }
                return .init(view: view, sector: staged) { [self] accepted in
                    activeSector = accepted
                    accept(step)
                }
            }
        }
        guard let scene else { throw RenderError.resources }
        return scene
    }

    func reportProbeAdmission() async throws {
        guard let asyncLoads else { throw RenderError.resources }
        await asyncLoads.finishPoll()
        guard let grant = lastGrant, let admitted = asyncLoads.lastAdmission else {
            throw RenderError.badCommand("The window probe ended before a prefetch decision")
        }
        try SectorFeedback.write(["grantBytes": grant, "admitted": admitted])
    }

    func streamedWindowProbeScene(capture: NativeFrameDiagnosticCaptureSession? = nil,
                                  adaptivePrefetch: Bool = false) throws -> NativeStreetScene {
        // Start from the same boot tile as interactive play. Suspending before
        // NSApplication.run can starve main-queue callbacks in the nested loop.
        let step = NativeStreetSceneInput(elapsedSeconds: 1.0 / 60, horizontal: 1)
        return try scene(adaptivePrefetch: adaptivePrefetch).replayingForWindowProbe(Array(repeating: step, count: 32), capture: capture)
    }

    private static func replayDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func replayPackDigests() throws -> [String] {
        try (0...2).map { sector in
            guard let url = try packURL(for: sector) else { throw RenderError.resources }
            return replayDigest(try StaticMeshPack.readData(from: url, maximumBytes: StaticMeshPack.maximumBytes))
        }
    }

    static func runNativeReplay(revision: String, toolchain: String, directory: URL, attended: Bool) throws {
        typealias Capture = NativeFrameDiagnosticCaptureSession
        struct Plan: Encodable {
            let mode, commit, toolchain, binarySHA256, buildID: String
            let displayID: UInt32
            let hardwareReportSHA256, routeSHA256, workloadSHA256: String
            let packSHA256: [String]
        }
        let target = Capture.Target(targetFPS: SectorRouteReplayTrace.framesPerSecond, outputMode: .native,
                                    internalWidth: 1920, internalHeight: 1080, outputWidth: 1920, outputHeight: 1080)
        let display = try NativeStreetApp.preflightReplayWindow(target: target, frameRate: .sixty)
        let hardware = NativeHardwareReport()
        guard let screen = hardware.display, screen.displayID == display, hardware.gpu != nil,
              let binary = Bundle.main.executableURL else { throw RenderError.resources }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let hardwareBytes = try encoder.encode(hardware)
        let trace = try SectorRouteReplayTrace()
        let packs = try replayPackDigests()
        let build = "streamed-sector-native-sdr-readback-v1"
        let settings: [String: Any] = [
            "contentVersion": build, "renderMode": "native", "targetFPS": target.targetFPS,
            "internalWidth": target.internalWidth, "internalHeight": target.internalHeight,
            "outputWidth": target.outputWidth, "outputHeight": target.outputHeight,
            "qualityOptions": ["sectorPackSHA256": packs, "directSDRReadback": "every-frame",
                               "sampleFrameID": trace.objectiveSample.frameID,
                               "sampleRouteFrameID": trace.objectiveSample.routeFrameID],
            "reconstructionSettings": NSNull()
        ]
        let workload = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        let plan = Plan(mode: attended ? "attended" : "prepare", commit: revision, toolchain: toolchain,
                        binarySHA256: replayDigest(try Data(contentsOf: binary, options: .mappedIfSafe)),
                        buildID: build, displayID: display, hardwareReportSHA256: replayDigest(hardwareBytes),
                        routeSHA256: trace.sha256, workloadSHA256: replayDigest(workload), packSHA256: packs)
        guard mkdir(directory.path, 0o700) == 0 else {
            throw RenderError.badCommand("Replay requires a new directory under a writable private parent")
        }
        try workload.write(to: directory.appendingPathComponent("settings.json"), options: .withoutOverwriting)
        try hardwareBytes.write(to: directory.appendingPathComponent("hardware-report.json"), options: .withoutOverwriting)
        try trace.routeJSON.write(to: directory.appendingPathComponent("route.json"), options: .withoutOverwriting)
        try encoder.encode(plan).write(to: directory.appendingPathComponent("plan.json"), options: .withoutOverwriting)
        guard attended else {
            print("Prepared native replay inputs. No frames presented.")
            return
        }
        let metadata = Capture.Metadata(evidenceScope: .physical, hostProfile: .currentDevice,
            source: .init(commit: revision, buildID: build, binarySHA256: plan.binarySHA256, toolchain: toolchain),
            hardwareReportSHA256: plan.hardwareReportSHA256, routeSHA256: plan.routeSHA256,
            workloadSHA256: plan.workloadSHA256, target: target)
        let outcome = try captureStreamedReplay(metadata: metadata, frameRate: .sixty,
            drainTimeout: .seconds(5), samplingReplayResources: true, captureAllDirectSDRFrames: true,
            sample: trace.objectiveSample, expectedDisplay: screen)
        let report: Capture.Report
        switch outcome {
        case .complete(let value), .incomplete(let value): report = value
        case .interrupted(let reason): throw RenderError.badCommand("Replay stopped before finalization (\(reason.rawValue))")
        }
        print("Replay frames=\(report.renderedFrames) callbacks=\(report.callbacksReceived) "
              + "missingPixels=\(report.missingPixelDigests) resources=\(report.resourceSampleCount) "
              + "breaks=\(report.segmentBreaks) invalidTimestamps=\(report.invalidTimestamps)")
        try report.writeCapture(in: directory, runName: "capture")
        guard case .complete = outcome, report.captureEvidenceComplete,
              report.resourceWindowCovered == true, try replayPackDigests() == packs else {
            throw RenderError.badCommand("Incomplete replay. Inspect the retained diagnostics.")
        }
        print("Native replay ledger saved. Independent evaluation required.")
    }

    static func captureStreamedReplay(
        metadata: NativeFrameDiagnosticCaptureSession.Metadata,
        frameRate: NativeStreetFrameRate, drainTimeout: DispatchTimeInterval,
        observingDirectSDRFrame: UInt64? = nil, samplingReplayResources: Bool = false,
        captureAllDirectSDRFrames: Bool = false, sample: NativeFrameDiagnosticCaptureSession.ReplaySample? = nil,
        expectedDisplay: NativeHardwareReport.Display
    ) throws -> NativeReplayCaptureCloseout {
        guard frameRate.rawValue == SectorRouteReplayTrace.framesPerSecond,
              metadata.target.targetFPS == frameRate.rawValue
        else { throw RenderError.badCommand("The bundled SectorRoute replay requires a 60 FPS target") }
        let trace = try SectorRouteReplayTrace()
        try trace.validate(expectedSHA256: metadata.routeSHA256)
        let route = try asyncRoute(streamedGeometry: true)
        // Enter the AppKit loop synchronously from startup. As in the interactive
        // probe, the boot tile is installed and the route owns subsequent loads.
        return try NativeStreetApp.captureReplayWindow(layout: Self.layout, title: "AEGIS · Streamed sector capture",
                                                       scene: route.scene(), replayInputs: trace.inputs, metadata: metadata,
                                                       frameRate: frameRate, drainTimeout: drainTimeout,
                                                       observingDirectSDRFrame: observingDirectSDRFrame,
                                                       samplingReplayResources: samplingReplayResources,
                                                       captureAllDirectSDRFrames: captureAllDirectSDRFrames,
                                                       sample: sample,
                                                       expectedDisplay: expectedDisplay,
                                                       acceptsReplayInput: { route.acceptsReplayInput($0) })
    }

    private func acceptsReplayInput(_ input: NativeStreetSceneInput) -> Bool {
        (!input.action || complete) && (!input.reset || (!complete && sector == 0))
    }

    /// Keep the queue, encoder and reusable targets on one actor across pacing suspensions.
    @MainActor
    private final class ReplayOutput {
        private let renderer: StreetRenderer
        private let targets: StreetOffscreenBindings
        private let encoder: NativeStreetPassEncoder
        let stream: NativeStreetMeshStream
        private(set) var settled: [Double]?

        init(scene: NativeStreetScene, device: any MTLDevice, plan: OffscreenFramePlan, pacedFrames: Int) throws {
            guard let streaming = scene.meshStreaming else { throw RenderError.resources }
            let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: SectorRoute.layout,
                                              meshTable: scene.meshTable.enablingOffscreenReplacement())
            self.renderer = renderer
            stream = try NativeStreetMeshStream(renderer: renderer, layout: SectorRoute.layout, table: scene.meshTable,
                                                streaming: streaming)
            targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            encoder = try NativeStreetPassEncoder(path: .directSDR, device: device, queue: renderer.queue)
            if pacedFrames > 0 {
                settled = []
                settled?.reserveCapacity(pacedFrames)
            }
        }

        func submit(_ input: NativeStreetFrameInput, retaining sector: NativeStreetScene.SectorBinding?, start: Double,
                    capture: NativeFrameDiagnosticCaptureSession.SerialReplayCheck) throws -> Bool {
            guard let command = renderer.queue.makeCommandBuffer(),
                  let frame = NativeStreetFrameAttachments(pass: targets.makeScenePass(),
                                                           drawableTexture: targets.output, device: command.device),
                  encoder.encode(renderer: renderer, input: input, frame: frame, slot: 0,
                                 command: command, elapsed: nil) == .scene else { throw RenderError.resources }
            try stream.trackSubmission(command, retaining: sector)
            guard capture.submit(input, cpuStart: start, command: command, output: targets.output) else { return false }
            // Host observation after GPU completion and digest drain. No drawable exists.
            settled?.append(CACurrentMediaTime())
            return true
        }
    }

    /// Opt-in serial integrity check. Retain the original v1 ledger and the resource rows
    /// together in memory so the caller can independently join their frame and route IDs.
    static func checkReplay(revision: String, toolchain: String, paced: Bool, sampleDirectory: URL? = nil) async throws -> Data {
        typealias Capture = NativeFrameDiagnosticCaptureSession
        struct Observation: Encodable {
            let device: String
            let measuredStart: Double
            let wallSeconds: Double
            let settledHostTimes: [Double]?
            let ledgerJSONL: String
            let resources: [Capture.FrameResources]
            let resourceWindowCovered: Bool
            let frameWindowCovered: Bool
            let captureEvidenceComplete: Bool
            let stagingBytes: Int
            let missingPresentationCallbacks: Int
        }
        let trace = try SectorRouteReplayTrace()
        let warmup = SectorRouteReplayTrace.warmupSteps
        let count = trace.inputs.count - warmup
        let side = 128
        guard let device = MTLCreateSystemDefaultDevice(), let binary = Bundle.main.executableURL,
              let plan = OffscreenFramePlan(width: side, height: side, maximumBufferBytes: device.maxBufferLength,
                                            budgetBytes: 1024 * 1024) else { throw RenderError.resources }
        let json = JSONEncoder()
        json.outputFormatting = [.sortedKeys]
        let hardware = try json.encode(NativeHardwareReport(device: device, screen: nil))
        let packs = try replayPackDigests()
        let build = if sampleDirectory != nil { "streamed-sector-sample-serial-sdr-v1" }
            else if paced { "streamed-sector-paced-serial-sdr-v1" }
            else { "streamed-sector-serial-sdr-v1" }
        let metadata = Capture.Metadata(
            evidenceScope: .synthetic, hostProfile: .synthetic,
            source: .init(commit: revision, buildID: build,
                          binarySHA256: replayDigest(try Data(contentsOf: binary, options: .mappedIfSafe)), toolchain: toolchain),
            hardwareReportSHA256: replayDigest(hardware), routeSHA256: trace.sha256,
            workloadSHA256: replayDigest(Data(([build, String(side)] + packs).joined(separator: "\n").utf8)),
            target: .init(targetFPS: SectorRouteReplayTrace.framesPerSecond, outputMode: .native,
                          internalWidth: side, internalHeight: side, outputWidth: side, outputHeight: side))
        let route = try asyncRoute(streamedGeometry: true)
        try await route.prepareAsync()
        let scene = try route.scene().replayingForWindowProbe(trace.inputs)
        let output = try ReplayOutput(scene: scene, device: device, plan: plan, pacedFrames: paced ? count : 0)
        let replay = NativeStreetSceneSession(scene: scene)

        let rate = Double(SectorRouteReplayTrace.framesPerSecond)
        @MainActor func waitUntil(_ target: Double) async throws {
            while true {
                let remaining = target - CACurrentMediaTime()
                guard remaining > 0 else { return }
                try await Task.sleep(for: .seconds(remaining))
            }
        }

        @MainActor func run(_ ticks: Range<Int>, capture: Capture.SerialReplayCheck?) async throws {
            for tick in ticks {
                if paced, let capture {
                    // Keep the absolute schedule after a stall. Never discard or relabel a late input.
                    try await waitUntil(capture.measuredStart + Double(tick - warmup) / rate)
                    if CACurrentMediaTime() >= capture.measuredStart + Double(count) / rate { break }
                }
                let previous = route.sector
                try autoreleasepool {
                    let start = CACurrentMediaTime()
                    let input = replay.advanceFrame(liveInput: .init(elapsedSeconds: 0), meshStream: output.stream).frame
                    guard case let .explicit(_, step) = input, step == UInt64(tick + 1),
                          route.acceptsReplayInput(trace.inputs[tick])
                    else { throw RenderError.badCommand("Streamed replay diverged at input \(tick + 1)") }
                    guard let capture else { return }
                    guard try output.submit(input, retaining: replay.activeSector, start: start, capture: capture)
                    else { throw RenderError.badCommand("Offscreen replay failed at input \(tick + 1)") }
                }
                // Let the fixture's real asynchronous loads settle between sectors, without adding input ticks.
                if route.sector != previous { try await route.prepareAsync() }
            }
        }
        try await run(0..<warmup, capture: nil)
        let check = try Capture.SerialReplayCheck(metadata: metadata, expectedFrames: count,
            sample: sampleDirectory == nil ? nil : trace.objectiveSample)
        try await run(warmup..<trace.inputs.count, capture: check)
        // Include the last tick's interval. Window coverage still uses actual admissions and readings.
        if paced { try await waitUntil(check.measuredStart + Double(count) / rate) }
        let duration = CACurrentMediaTime() - check.measuredStart
        guard case .finalized(let report) = check.finish(),
              let pixels = report.pixelWindow, let resources = report.resourceWindow else {
            throw RenderError.badCommand("Serial replay failed to finalize")
        }
        let submitted = output.settled?.count ?? count
        guard let ledger = report.ledgerJSONL, !resources.rows.isEmpty,
              pixels.valid, pixels.attached == submitted, pixels.bufferCount == 1, pixels.stagingBytes == plan.readbackBytes,
              report.renderedFrames == submitted, report.missingGPUCompletions == 0, report.missingPixelDigests == 0,
              report.droppedEvents == 0, report.invalidFrameRecords == 0, report.callbacksReceived == 0,
              report.missingPresentationCallbacks == submitted, !report.captureEvidenceComplete
        else {
            throw RenderError.badCommand("Serial replay incomplete after \(duration)s: rendered=\(report.renderedFrames) "
                + "missingGPU=\(report.missingGPUCompletions) attached=\(pixels.attached) drops=\(report.droppedEvents) "
                + "resources=\(resources.rows.count) callbacks=\(report.callbacksReceived)")
        }
        if let sampleDirectory {
            try report.writeCapture(in: sampleDirectory.deletingLastPathComponent(), runName: sampleDirectory.lastPathComponent)
        }
        return try json.encode(Observation(
            device: device.name, measuredStart: check.measuredStart, wallSeconds: duration,
            settledHostTimes: output.settled,
            ledgerJSONL: String(decoding: ledger, as: UTF8.self), resources: resources.rows,
            resourceWindowCovered: resources.covered, frameWindowCovered: report.frameWindowCovered,
            captureEvidenceComplete: report.captureEvidenceComplete, stagingBytes: pixels.stagingBytes,
            missingPresentationCallbacks: report.missingPresentationCallbacks))
    }

    private struct Step: Sendable {
        let distance: Double
        let complete: Bool
    }

    private func propose(_ input: NativeStreetSceneInput) -> Step? {
        var nextDistance = distance
        var nextComplete = complete
        if input.reset { resetPending = true }
        if let asyncLoads {
            let requestedSector = resetPending ? 0 : sector
            if asyncRequestedSector == requestedSector {
                asyncLoads.poll()
            } else if let needed = try? requests(around: requestedSector) {
                asyncLoads.poll(needed)
                asyncRequestedSector = requestedSector
            }
        }
        if resetPending {
            guard asyncLoads == nil || visibleMesh(for: 0) != nil else { return nil }
            nextDistance = 1
            nextComplete = false
        } else {
            nextDistance = min(Self.collisionLimit, max(0.5, distance + Double(input.horizontal) * input.elapsedSeconds * 6))
            let nextSector = Int(nextDistance / Self.sectorWidth)
            if asyncLoads != nil, nextSector != sector, visibleMesh(for: nextSector) == nil {
                // Hold on the resident side of the seam, in either direction.
                if nextSector > sector {
                    nextDistance = max(distance, Double(nextSector) * Self.sectorWidth - 0.01)
                } else {
                    nextDistance = min(distance, Double(sector) * Self.sectorWidth + 0.01)
                }
            }
            if input.action, abs(nextDistance - 18) <= 1 { nextComplete = true }
        }
        let readyRevision = asyncLoads?.revision
        guard nextDistance != distance || nextComplete != complete || readyRevision != lastReadyRevision
                || installedRevision != lastInstalledRevision || (installedMeshes != nil && activeSector == nil) else {
            resetPending = false
            return nil
        }
        return Step(distance: nextDistance, complete: nextComplete)
    }

    private func accept(_ step: Step) {
        distance = step.distance
        complete = step.complete
        resetPending = false
        lastReadyRevision = asyncLoads?.revision
        lastInstalledRevision = installedRevision
    }

    private enum StreamedReplay {
        case checkpoints([Checkpoint])
        case report(StreamedSectorReport, sampleTeardown: () throws -> StreamedSectorReport.Teardown)
    }

    static func verifyStreamed(measure: Bool = false, mappedGoalPack: URL? = nil,
                               twoCellStorefront: Bool = false, feedback: SectorFeedback.Mode? = nil) async throws -> Data {
        let replay = try await replayStreamed(measure: measure, mappedGoalPack: mappedGoalPack,
                                              twoCellStorefront: twoCellStorefront, feedback: feedback)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        switch replay {
        case .checkpoints(let checkpoints):
            return try encoder.encode(checkpoints)
        case .report(var report, let sampleTeardown):
            report.afterTeardown = try sampleTeardown()
            return try encoder.encode(report)
        }
    }

    private static func replayStreamed(measure: Bool, mappedGoalPack: URL?,
                                       twoCellStorefront: Bool, feedback: SectorFeedback.Mode?) async throws -> StreamedReplay {
        guard !twoCellStorefront || (measure && mappedGoalPack != nil) else { throw RenderError.resources }
        do {
            _ = try loadPack(sector: 0, url: packURL(for: 0), reservedBytes: 1)
            throw RenderError.badCommand("The sector loader accepted a mesh above its declared reservation")
        } catch SectorAssetError.reservationExceeded(0) {
            // Expected: the same valid pack loads under the route's normal budget.
        }
        let route = try asyncRoute(streamedGeometry: true, mappedGoalPack: mappedGoalPack,
                                   twoCellStorefront: twoCellStorefront)
        let scene = try route.scene(adaptivePrefetch: feedback == .asynchronous)
        guard let loads = route.asyncLoads, let streaming = scene.meshStreaming,
              let meshBudget = streaming.residencyBudget,
              let device = MTLCreateSystemDefaultDevice(),
              let plan = OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                            budgetBytes: 1024 * 1024) else { throw RenderError.resources }
        var observer = feedback != nil && feedback != .asynchronous ? try SectorFeedback(ledger: meshBudget, tileBytes: UInt64(route.sectorBytes)) : nil
        var measurements = measure ? StreamedSectorMeasurements() : nil
        measurements?.recordPhase("beforeRenderer", memory: .init(device: device), logicalMeshBytes: 0, installedHandles: [])
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: layout,
                                          meshTable: scene.meshTable.enablingOffscreenReplacement())
        let stream = try NativeStreetMeshStream(renderer: renderer, layout: layout, table: scene.meshTable,
                                                streaming: streaming)
        let session = NativeStreetSceneSession(scene: scene)
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let heldTargets = try mappedGoalPack.map { _ in try StreetOffscreenBindings.allocate(plan: plan, device: device) }
        let idle = NativeStreetSceneInput(elapsedSeconds: 0)
        let stepSeconds = 1.0 / Double(SectorRouteReplayTrace.framesPerSecond)
        let right = NativeStreetSceneInput(elapsedSeconds: stepSeconds, horizontal: 1)
        let left = NativeStreetSceneInput(elapsedSeconds: stepSeconds, horizontal: -1)
        var replayStep: UInt64 = 0

        func advance(_ input: NativeStreetSceneInput) {
            let start = measure ? DispatchTime.now().uptimeNanoseconds : 0
            _ = stream.advance(session, input: input)
            if measure {
                let duration = DispatchTime.now().uptimeNanoseconds - start
                observer?.recordUpdate(duration)
                let elapsed = Double(duration) / 1_000_000
                measurements?.recordUpdate(elapsed, change: stream.lastChange, logicalMeshBytes: stream.logicalMeshBytesInUse())
                replayStep += 1
            }
        }

        func settle(around sector: Int) async throws {
            let start = measure ? DispatchTime.now().uptimeNanoseconds : 0
            try await loads.drain(route.requests(around: sector))
            if measure {
                let duration = DispatchTime.now().uptimeNanoseconds - start
                observer?.begin(settlingSince: start, elapsed: duration)
                measurements?.recordLoadSettlement(Double(duration) / 1_000_000)
            }
            for _ in 0..<SectorRouteReplayTrace.settleSteps { advance(idle) }
        }

        // Diagnostic only. The witness must never keep the generation being checked alive.
        final class OwnerWitness {
            weak var value: Activation.Snapshot?

            init(_ snapshot: Activation.Snapshot? = nil) { value = snapshot }

            func matches(_ other: OwnerWitness) -> Bool {
                guard let value else { return false }
                return value === other.value
            }
        }
        let submitted = OwnerWitness()
        var firstOwnershipMismatch: String?

        struct ReplayFrame {
            let snapshot: BoxSceneSnapshot
            let sector: NativeStreetScene.SectorBinding
        }

        // Each gated submission has a distinct signal. A callback may finish before
        // the actor starts waiting, including when Metal reports an error.
        struct ReplayGate {
            let event: any MTLSharedEvent
            let completion = DispatchGroup()
        }

        func waitForCompletion(_ signal: DispatchGroup) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                signal.notify(queue: .global(qos: .userInitiated)) { @Sendable in continuation.resume() }
            }
        }

        func currentFrame(snapshot: BoxSceneSnapshot? = nil) throws -> ReplayFrame {
            guard let sector = session.activeSector else { throw RenderError.resources }
            return ReplayFrame(snapshot: snapshot ?? session.snapshot, sector: sector)
        }

        func submit(to bindings: StreetOffscreenBindings, frame: ReplayFrame,
                    waitingFor gate: ReplayGate? = nil) throws -> any MTLCommandBuffer {
            guard let command = renderer.queue.makeCommandBuffer() else { throw RenderError.resources }
            if let gate { command.encodeWaitForEvent(gate.event, value: 1) }
            guard renderer.encode(snapshot: frame.snapshot, aspect: 1, pass: bindings.makeScenePass(), command: command)
            else { throw RenderError.resources }
            try bindings.encodeReadback(command)
            submitted.value = frame.sector.owner as? Activation.Snapshot
            try stream.trackSubmission(command, retaining: frame.sector)
            if let signal = gate?.completion {
                signal.enter()
                command.addCompletedHandler { @Sendable _ in signal.leave() }
            }
            command.commit()
            return command
        }

        func read(_ bindings: StreetOffscreenBindings) -> Data {
            Data(bytes: bindings.readback.contents(), count: plan.readbackBytes)
        }

        func digest(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }

        typealias PendingCapture = (command: any MTLCommandBuffer, step: UInt64, phase: String?)

        func beginCapture(_ phase: String?, snapshot: BoxSceneSnapshot? = nil,
                          waitingFor successor: ReplayGate? = nil) throws -> PendingCapture {
            guard phase == nil || snapshot == nil else {
                throw RenderError.badCommand("A measured route phase must use the session snapshot")
            }
            if snapshot == nil {
                guard let active = route.activeSector, session.activeSector?.owner === active,
                      active.generation.manifest.sectorID == UInt64(route.sector),
                      active.frameOrigin == route.origin.offset(by: [Double(route.sector) * sectorWidth, 0, 0]),
                      session.snapshot.meshPlacements?.contains(where: { $0.resource == active.generation.render.payload }) == true
                else { throw RenderError.badCommand("Streamed route and accepted sector diverged") }
            }
            let submittedReplayStep = replayStep
            let command = try submit(to: targets, frame: currentFrame(snapshot: snapshot), waitingFor: successor)
            return (command, submittedReplayStep, phase)
        }

        func finishCapture(_ pending: PendingCapture) throws -> Data {
            let (command, submittedReplayStep, phase) = pending
            guard command.status == .completed else { throw RenderError.resources }
            let pixels = read(targets)
            if measure, let phase {
                let logicalBytes = stream.logicalMeshBytesInUse()
                let charges = meshBudget.snapshot
                guard charges.currentLogicalByteCount == logicalBytes,
                      charges.staging.estimatedByteCount == 0, charges.staging.peakEstimatedByteCount > 0,
                      charges.inFlightRetirement.logicalByteCount == 0,
                      charges.liveLeaseCount == stream.installedHandles.count else {
                    throw RenderError.badCommand("Completed route frame has inconsistent mesh charges")
                }
                let gpuMS = (command.gpuEndTime - command.gpuStartTime) * 1000
                guard gpuMS.isFinite, gpuMS > 0 else { throw RenderError.badCommand("Invalid route GPU timing") }
                try observer?.complete(step: submittedReplayStep, gpuMS: gpuMS, residency: charges)
                measurements?.recordPhase(phase, memory: .init(device: device),
                                          logicalMeshBytes: logicalBytes,
                                          installedHandles: stream.installedHandles, gpuCommandMS: gpuMS,
                                          routeFrameId: "route-\(submittedReplayStep)", readbackSHA256: digest(pixels))
            }
            return pixels
        }

        func capture(_ phase: String? = nil, snapshot: BoxSceneSnapshot? = nil) throws -> Data {
            let pending = try beginCapture(phase, snapshot: snapshot)
            pending.command.waitUntilCompleted()
            return try finishCapture(pending)
        }

        @MainActor func reset(
            goalOwner: OwnerWitness, expectedGoalPixels: Data,
            submitGoal: (StreetOffscreenBindings, ReplayGate) throws -> any MTLCommandBuffer
        ) async throws -> Data {
            let initialHandles: Set<SceneMeshResourceTable.Handle> = [streamedHandle(for: 0), streamedHandle(for: 1)]
            guard let heldTargets else {
                advance(.init(elapsedSeconds: 0, reset: true))
                try await settle(around: 0)
                return try capture("reset")
            }
            let returning = OwnerWitness(route.activeSector)
            // The current binding is the negative control for the saved frame.
            guard returning.matches(submitted), returning.value?.generation.manifest.sectorID == 1,
                  goalOwner.value != nil, !goalOwner.matches(submitted),
                  let fence = device.makeSharedEvent(), let successor = device.makeSharedEvent()
            else { throw RenderError.badCommand("Missing sector 1 return control or reset gates") }
            let chargedBeforeReset = stream.logicalMeshBytesInUse()
            defer {
                fence.signaledValue = 1
                successor.signaledValue = 1
            }
            let goalGate = ReplayGate(event: fence)
            let held = try submitGoal(heldTargets, goalGate)
            let matchedGoal = goalOwner.matches(submitted)
            let matchedReturn = returning.matches(submitted)
            guard session.activeSector?.owner === returning.value, route.activeSector === returning.value else {
                throw RenderError.badCommand("Replaying the goal changed the active sector")
            }
            advance(.init(elapsedSeconds: 0, reset: true))
            try await settle(around: 0)
            let pending = meshBudget.snapshot
            guard stream.installedHandles == initialHandles, stream.logicalMeshBytesInUse() == chargedBeforeReset,
                  pending.currentLogicalByteCount == chargedBeforeReset,
                  pending.inFlightRetirement.logicalByteCount > 0,
                  held.status != .completed, held.status != .error
            else { throw RenderError.badCommand("The pending command did not retain the evicted sector charge") }
            // The active scene is now sector 0. Only the blocked command should own sector 2.
            let pendingOwners = [goalOwner.value != nil, returning.value != nil]
            var retiredOwners: [Bool] = []
            let resetGate = ReplayGate(event: successor)
            let pendingReset = try beginCapture("reset", waitingFor: resetGate)
            let resetCommand = pendingReset.command
            measurements?.recordPhase("pendingRetirement", memory: .init(device: device),
                                      logicalMeshBytes: stream.logicalMeshBytesInUse(),
                                      installedHandles: stream.installedHandles)
            // Suspend until the saved frame retires while the reset command remains gated.
            fence.signaledValue = 1
            await waitForCompletion(goalGate.completion)
            if held.status == .completed, resetCommand.status != .completed, resetCommand.status != .error {
                retiredOwners = [goalOwner.value != nil, returning.value != nil]
            }
            successor.signaledValue = 1
            await waitForCompletion(resetGate.completion)
            let pixels = try finishCapture(pendingReset)
            let remaining = stream.logicalMeshBytesInUse()
            let settled = meshBudget.snapshot
            guard held.status == .completed, read(heldTargets) == expectedGoalPixels,
                  remaining < chargedBeforeReset, settled.currentLogicalByteCount == remaining,
                  settled.inFlightRetirement.logicalByteCount == 0,
                  settled.liveLeaseCount == initialHandles.count else {
                throw RenderError.badCommand("The retired sector did not preserve its pixels or release its charge")
            }
            // Keep all pixel, charge and teardown checks running even on an ownership mismatch.
            let matchedReset = submitted.value?.generation.manifest.sectorID == 0 && submitted.value === route.activeSector
            let valid = matchedGoal && !matchedReturn && pendingOwners == [true, false]
                && retiredOwners == [false, false] && matchedReset
            if !valid, firstOwnershipMismatch == nil {
                firstOwnershipMismatch = "Saved goal ownership mismatch (goal, return) bound=\([matchedGoal, matchedReturn]) "
                    + "aliveWhilePending=\(pendingOwners) aliveAfterCompletion=\(retiredOwners)"
                    + " resetMatched=\(matchedReset)"
            }
            return pixels
        }

        try await settle(around: 0)
        let before = try capture("start")
        guard stream.installedHandles == [streamedHandle(for: 0), streamedHandle(for: 1)] else {
            throw RenderError.badCommand("The streamed route did not install its first neighbor")
        }
        let cycles = measure ? 8 : 1
        var goal = route.checkpoint
        var goalPackChangedPixels: Int?
        var firstCellChangedPixels: Int?
        var firstCellSHA: String?
        var firstCellControlSHA: String?
        var goalCellSHA: String?
        var goalCellControlSHA: String?
        var firstCellUnrelatedSHA: String?
        var goalCellUnrelatedSHA: String?
        var firstCellIsolatedSHA: String?
        var goalCellIsolatedSHA: String?
        func changedPixels(_ a: Data, _ b: Data) -> Int {
            stride(from: 0, to: a.count, by: 4).reduce(0) { count, pixel in
                count + (a[pixel..<(pixel + 4)].elementsEqual(b[pixel..<(pixel + 4)]) ? 0 : 1)
            }
        }
        func crossToMiddle(_ input: NativeStreetSceneInput, steps: Int) async throws {
            let checkpoint = replayStep
            let next = 2 - route.sector
            advance(input)
            // Join only the scheduling task outside the callback. Observe the
            // actual stream state later, when the tile first becomes required.
            if feedback == .asynchronous {
                await loads.finishPoll()
                guard loads.ready.count == 2, loads.ready[next] == nil else {
                    throw RenderError.badCommand("Speculative sector became visible before handoff")
                }
            }
            let admission = loads.lastAdmission
            for _ in 1..<steps { advance(input) }
            try await settle(around: 1)
            if feedback == .prefetch, next == 2 {
                guard let handoff = loads.lastHandoff, handoff.request.id == next,
                      [.resident, .absent, .deferred].contains(handoff.prior) else {
                    throw RenderError.badCommand("Invalid settled prefetch handoff")
                }
            }
            guard feedback == .asynchronous else { return }
            guard let admitted = admission, let grant = route.lastGrant,
                  !admitted || grant >= UInt64(route.sectorBytes),
                  let handoff = loads.lastHandoff, handoff.request.id == next,
                  admitted ? [.resident, .loading].contains(handoff.prior) : [.absent, .deferred].contains(handoff.prior),
                  let payload = loads.ready[next], let lane = payload.lane,
                  lane.manifest.matchesRequest(sectorID: UInt64(next), generationID: handoff.request.generationID,
                                               origin: handoff.request.origin, residentBytes: handoff.request.residentBytes),
                  stream.installedHandles.contains(payload.handle),
                  session.snapshot.meshPlacements?.contains(where: { $0.resource == payload.handle }) == true else {
                throw RenderError.badCommand("Missing or inconsistent measured sector handoff")
            }
            try SectorFeedback.write(["prefetchAfter": "route-\(checkpoint)", "sector": next,
                "grantBytes": grant, "admitted": admitted, "priorLoad": String(describing: handoff.prior),
                "generation": handoff.request.generationID, "requiredFrame": "route-\(replayStep)"])
        }
        for _ in 0..<cycles {
            if feedback == .prefetch {
                guard let decision = observer?.takeDecision(),
                      let next = try route.requests(around: 1).first(where: { $0.id == 2 }) else {
                    throw RenderError.resources
                }
                let admitted = try await loads.prefetch(next, decision: decision)
                try SectorFeedback.write(["prefetchAfter": "route-\(replayStep)", "sector": next.id,
                                          "residentBeforeMovement": admitted])
            }
            try await crossToMiddle(right, steps: SectorRouteReplayTrace.stepsToMiddle)
            guard route.checkpoint.sector == 1, stream.installedHandles.count == 3 else {
                throw RenderError.badCommand("The streamed route did not reach its three-mesh window")
            }
            let middlePixels = try capture("middle")
            if twoCellStorefront {
                let snapshot = session.snapshot
                guard let placements = snapshot.meshPlacements,
                      let control = BoxSceneSnapshot(eye: snapshot.eye, target: snapshot.target, boxes: snapshot.boxes,
                          meshPlacements: placements.filter { $0.resource != streamedHandle(for: 1) })
                else { throw RenderError.resources }
                let without = try capture(snapshot: control)
                let changed = stride(from: 0, to: middlePixels.count, by: 4).reduce(0) { count, pixel in
                    count + (middlePixels[pixel..<(pixel + 4)].elementsEqual(without[pixel..<(pixel + 4)]) ? 0 : 1)
                }
                guard changed > 100, firstCellChangedPixels == nil || firstCellChangedPixels == changed else {
                    throw RenderError.badCommand("First cell storefront did not contribute repeatable visible pixels")
                }
                firstCellChangedPixels = changed
                let imageSHA = digest(middlePixels), controlSHA = digest(without)
                guard firstCellSHA == nil || (firstCellSHA == imageSHA && firstCellControlSHA == controlSHA) else {
                    throw RenderError.badCommand("First cell images changed between identical cycles")
                }
                firstCellSHA = imageSHA
                firstCellControlSHA = controlSHA
                guard let unrelated = BoxSceneSnapshot(eye: snapshot.eye, target: snapshot.target, boxes: snapshot.boxes,
                    meshPlacements: placements.filter {
                        $0.resource != streamedHandle(for: 1) && $0.resource != streamedHandle(for: 2)
                    }) else { throw RenderError.resources }
                let unrelatedPixels = try capture(snapshot: unrelated)
                let unrelatedSHA = digest(unrelatedPixels)
                guard firstCellUnrelatedSHA == nil || firstCellUnrelatedSHA == unrelatedSHA else {
                    throw RenderError.badCommand("First cell unrelated view changed between identical cycles")
                }
                firstCellUnrelatedSHA = unrelatedSHA
                guard let isolated = BoxSceneSnapshot(eye: snapshot.eye, target: snapshot.target, boxes: snapshot.boxes,
                    meshPlacements: placements.filter { $0.resource != streamedHandle(for: 2) })
                else { throw RenderError.resources }
                let isolatedPixels = try capture(snapshot: isolated), isolatedSHA = digest(isolatedPixels)
                guard changedPixels(isolatedPixels, unrelatedPixels) > 100,
                      firstCellIsolatedSHA == nil || firstCellIsolatedSHA == isolatedSHA else {
                    throw RenderError.badCommand("First cell isolated placement not visible or repeatable")
                }
                firstCellIsolatedSHA = isolatedSHA
            }
            for _ in 0..<SectorRouteReplayTrace.stepsFromMiddleToGoal { advance(right) }
            try await settle(around: 2)
            advance(.init(elapsedSeconds: 0, action: true))
            goal = route.checkpoint
            guard goal.sector == 2, goal.complete,
                  stream.installedHandles == [streamedHandle(for: 1), streamedHandle(for: 2)] else {
                throw RenderError.badCommand("The streamed route did not cross or evict its starting mesh")
            }
            // Save the view and its binding in the same actor turn, before returning to sector 1.
            var savedGoal: ReplayFrame?
            if heldTargets != nil { savedGoal = try currentFrame() }
            let goalOwner = OwnerWitness(route.activeSector)
            let atGoal = try capture("goal")
            if heldTargets != nil {
                guard goalOwner.matches(submitted), goalOwner.value?.generation.manifest.sectorID == 2
                else { throw RenderError.badCommand("Missing sector 2 goal control") }
            }
            if twoCellStorefront {
                for _ in 0..<55 { advance(right) }
                guard abs(route.checkpoint.distanceMeters - collisionLimit) < 0.001, route.checkpoint.complete else {
                    throw RenderError.badCommand("End wall collision did not hold the completed objective")
                }
                for _ in 0..<35 { advance(left) }
                guard abs(route.checkpoint.distanceMeters - 18) < 0.001, route.checkpoint.complete else {
                    throw RenderError.badCommand("Objective changed during collision and return")
                }
            }
            if mappedGoalPack != nil {
                guard let snapshot = savedGoal?.snapshot else { throw RenderError.resources }
                let goalHandle = streamedHandle(for: 2)
                guard let placements = snapshot.meshPlacements,
                      let control = BoxSceneSnapshot(eye: snapshot.eye, target: snapshot.target, boxes: snapshot.boxes,
                                                     meshPlacements: placements.filter { $0.resource != goalHandle })
                else { throw RenderError.resources }
                let withoutPack = try capture(snapshot: control)
                var changed = 0
                for pixel in stride(from: 0, to: atGoal.count, by: 4) {
                    let channels = pixel..<(pixel + 4)
                    if !atGoal[channels].elementsEqual(withoutPack[channels]) { changed += 1 }
                }
                guard changed > 100, goalPackChangedPixels == nil || goalPackChangedPixels == changed else {
                    throw RenderError.badCommand("Goal sector pack did not contribute repeatable visible pixels")
                }
                goalPackChangedPixels = changed
                if twoCellStorefront {
                    let imageSHA = digest(atGoal), controlSHA = digest(withoutPack)
                    guard goalCellSHA == nil || (goalCellSHA == imageSHA && goalCellControlSHA == controlSHA) else {
                        throw RenderError.badCommand("Goal cell images changed between identical cycles")
                    }
                    goalCellSHA = imageSHA
                    goalCellControlSHA = controlSHA
                    guard let unrelated = BoxSceneSnapshot(eye: snapshot.eye, target: snapshot.target, boxes: snapshot.boxes,
                        meshPlacements: placements.filter {
                            $0.resource != streamedHandle(for: 1) && $0.resource != streamedHandle(for: 2)
                        }) else { throw RenderError.resources }
                    let unrelatedPixels = try capture(snapshot: unrelated)
                    let unrelatedSHA = digest(unrelatedPixels)
                    guard goalCellUnrelatedSHA == nil || goalCellUnrelatedSHA == unrelatedSHA else {
                        throw RenderError.badCommand("Goal cell unrelated view changed between identical cycles")
                    }
                    goalCellUnrelatedSHA = unrelatedSHA
                    guard let isolated = BoxSceneSnapshot(eye: snapshot.eye, target: snapshot.target, boxes: snapshot.boxes,
                        meshPlacements: placements.filter { $0.resource != streamedHandle(for: 1) })
                    else { throw RenderError.resources }
                    let isolatedPixels = try capture(snapshot: isolated), isolatedSHA = digest(isolatedPixels)
                    guard changedPixels(isolatedPixels, unrelatedPixels) > 100,
                          goalCellIsolatedSHA == nil || goalCellIsolatedSHA == isolatedSHA else {
                        throw RenderError.badCommand("Goal cell isolated placement not visible or repeatable")
                    }
                    goalCellIsolatedSHA = isolatedSHA
                }
            }
            try await crossToMiddle(left, steps: SectorRouteReplayTrace.stepsFromGoalToMiddle)
            guard route.checkpoint.sector == 1, stream.installedHandles.count == 3 else {
                throw RenderError.badCommand("The streamed route did not repopulate the window on return")
            }
            _ = try capture("return")
            let resetPixels = try await reset(goalOwner: goalOwner, expectedGoalPixels: atGoal) { targets, gate in
                guard let frame = savedGoal else { throw RenderError.resources }
                // The synchronous handoff ends here even on error. A submitted command now owns the binding.
                defer { savedGoal = nil }
                return try submit(to: targets, frame: frame, waitingFor: gate)
            }
            guard route.checkpoint.sector == 0, !route.complete,
                  stream.installedHandles == [streamedHandle(for: 0), streamedHandle(for: 1)],
                  resetPixels == before, atGoal != before, Set(before).count > 12 else {
                throw RenderError.badCommand("The streamed route did not restore its initial installed set and pixels")
            }
        }
        if let measurements {
            guard measurements.peakLogicalMeshBytes <= route.meshBudgetBytes else {
                throw RenderError.badCommand("The streamed route exceeded its logical mesh budget")
            }
            guard let lastFrameID = measurements.phases.last?.routeFrameId else {
                throw RenderError.badCommand("The measured route ended without a completed frame")
            }
            let report = measurements.report(device: device.name, width: plan.width, height: plan.height,
                                             cycles: cycles, budgetBytes: route.meshBudgetBytes,
                                             goalPackChangedPixels: goalPackChangedPixels,
                                             firstCellChangedPixels: firstCellChangedPixels,
                                             firstCellSHA: firstCellSHA, firstCellControlSHA: firstCellControlSHA,
                                             goalCellSHA: goalCellSHA, goalCellControlSHA: goalCellControlSHA,
                                             firstCellUnrelatedSHA: firstCellUnrelatedSHA,
                                             goalCellUnrelatedSHA: goalCellUnrelatedSHA,
                                             firstCellIsolatedSHA: firstCellIsolatedSHA,
                                             goalCellIsolatedSHA: goalCellIsolatedSHA)
            // The replay owns the GPU work. Sample only after returning from that owning scope.
            return .report(report) { [weak renderer, weak stream, firstOwnershipMismatch] in
                guard renderer == nil, stream == nil else {
                    throw RenderError.badCommand("The streamed route still owns its renderer or mesh stream after teardown")
                }
                if let firstOwnershipMismatch { throw RenderError.badCommand(firstOwnershipMismatch) }
                return .init(afterRouteFrameId: lastFrameID, memory: .init(device: device))
            }
        }
        if let firstOwnershipMismatch { throw RenderError.badCommand(firstOwnershipMismatch) }
        return .checkpoints([goal, route.checkpoint])
    }

    static func verifyAsync() async throws -> Data {
        let bootRoute = try asyncRoute()
        let boot = NativeStreetSceneSession(scene: try bootRoute.scene())
        guard boot.snapshot.meshPlacements?.count == 1 else {
            throw RenderError.badCommand("Async native startup did not use the bundled start tile")
        }
        try await bootRoute.prepareAsync()
        boot.advance(.init(elapsedSeconds: 0))
        guard boot.snapshot.meshPlacements?.count == 2 else {
            throw RenderError.badCommand("Async native startup did not add its neighbor")
        }

        let gate = SectorRouteCheckGate()
        await gate.hold(2)
        let tile = Self.tile
        let route = try SectorRoute { request in
            try await gate.wait(for: request.id)
            return SectorRouteMesh(handle: tile)
        }
        return try await route.verifyAsync(gate)
    }

    private func verifyAsync(_ gate: SectorRouteCheckGate) async throws -> Data {
        guard let asyncLoads else { throw RenderError.resources }
        try await prepareAsync()
        let scene = try scene()
        let session = NativeStreetSceneSession(scene: scene)
        let start = checkpoint
        let step = NativeStreetSceneInput(elapsedSeconds: 1.0 / 60, horizontal: 1)
        for _ in 0..<180 { session.advance(step) }
        await asyncLoads.finishPoll()
        let waiting = checkpoint
        guard waiting.sector == 1, (15.99..<16).contains(waiting.distanceMeters),
              session.snapshot.meshPlacements?.count == 2 else {
            throw RenderError.badCommand("Async route did not hold at sector 1 (distance \(waiting.distanceMeters), "
                                         + "resident \(waiting.residentSectors), rendered \(session.snapshot.meshPlacements?.count ?? 0))")
        }
        await gate.release(2)
        try await asyncLoads.drain(requests(around: sector))
        session.advance(.init(elapsedSeconds: 0))
        guard checkpoint.distanceMeters == waiting.distanceMeters, session.snapshot.meshPlacements?.count == 3 else {
            throw RenderError.badCommand("The new sector did not appear while the route was stationary")
        }
        for _ in 0..<20 { session.advance(step) }
        session.advance(.init(elapsedSeconds: 0, action: true))
        let crossed = checkpoint
        guard crossed.sector == 2, crossed.complete else {
            throw RenderError.badCommand("Async route did not cross and complete its objective")
        }
        try await asyncLoads.drain(requests(around: sector))
        // Inject a failed optional tile before the reverse crossing. The
        // required retry must still obey the existing reset and seam gates.
        await gate.rejectNext(0)
        guard let next = try requests(around: 0).first else { throw RenderError.resources }
        try await asyncLoads.verifyFailedPrefetch(next)
        await gate.hold(0)
        let reverse = NativeStreetSceneInput(elapsedSeconds: 1.0 / 60, horizontal: -1)
        for _ in 0..<110 { session.advance(reverse) }
        await asyncLoads.finishPoll()
        let returnWait = checkpoint
        guard asyncLoads.lastHandoff?.request == next, asyncLoads.lastHandoff?.prior == .failed,
              returnWait.sector == 1, (8...8.010001).contains(returnWait.distanceMeters) else {
            throw RenderError.badCommand("Async route did not wait at the reverse seam")
        }
        let previous = session.snapshot
        session.advance(.init(elapsedSeconds: 0, reset: true))
        await asyncLoads.finishPoll()
        guard session.snapshot == previous, resetPending else {
            throw RenderError.badCommand("Async reset did not wait for its destination")
        }
        await gate.release(0)
        try await asyncLoads.drain(requests(around: 0))
        session.advance(.init(elapsedSeconds: 0))
        guard !resetPending, session.snapshot == scene.snapshot, !complete else {
            throw RenderError.badCommand("Async reset did not restore the initial snapshot")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode([start, waiting, crossed, returnWait, checkpoint])
    }

    func verify() throws -> Data {
        let scene = try scene()
        let session = NativeStreetSceneSession(scene: scene)
        let start = checkpoint
        session.advance(.init(elapsedSeconds: 0, action: true))
        guard !complete else { throw RenderError.badCommand("Goal completed before the crossing") }
        for _ in 0..<80 {
            session.advance(.init(elapsedSeconds: 1.0 / 60, horizontal: 1))
        }
        let middle = checkpoint
        guard middle.sector == 1, middle.residentSectors == 3 else {
            throw RenderError.badCommand("The middle sector window did not reach its expected resident set")
        }
        for _ in 0..<90 {
            session.advance(.init(elapsedSeconds: 1.0 / 60, horizontal: 1))
        }
        guard sector == 2, abs(distance - 18) < 0.001, session.snapshot != scene.snapshot else {
            throw RenderError.badCommand("Sector crossing did not advance the route")
        }
        session.advance(.init(elapsedSeconds: 0, action: true))
        let goal = checkpoint
        for _ in 0..<10 {
            session.advance(.init(elapsedSeconds: 0.1, horizontal: 1))
        }
        let blocked = checkpoint
        session.advance(.init(elapsedSeconds: 0, reset: true))
        guard goal.complete, blocked.distanceMeters == Self.collisionLimit, session.snapshot == scene.snapshot,
              window.residentCount == 2, !complete else {
            throw RenderError.badCommand("Goal, collision, or reset check failed")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode([start, middle, goal, blocked, checkpoint])
    }
}

private actor SectorRouteCheckGate {
    private var held: Set<Int> = []
    private var rejected: Int?

    func rejectNext(_ sector: Int) { rejected = sector }
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]

    func hold(_ sector: Int) { held.insert(sector) }

    func wait(for sector: Int) async throws {
        if rejected == sector {
            rejected = nil
            throw RenderError.resources
        }
        if held.contains(sector) { await withCheckedContinuation { waiters[sector] = $0 } }
    }

    func release(_ sector: Int) {
        held.remove(sector)
        waiters.removeValue(forKey: sector)?.resume()
    }
}

extension SectorRoute {
    // Persist semantic state only. Rebuild mesh bindings through the same window
    // reconciliation as the playable --sector-route sample.
    private struct Save: Codable, Equatable {
        let version: Int
        let playerMeters: Double
        let beaconComplete: Bool
        let sectorIDs: [Int]
    }

    private nonisolated static func decodeSave(_ data: Data) throws -> Save {
        struct Version: Decodable { let version: Int }
        struct Legacy: Decodable { let distance: Double; let complete: Bool }
        let decoder = JSONDecoder()
        let version = try decoder.decode(Version.self, from: data).version
        let value: Save
        switch version {
        case 1:
            let old = try decoder.decode(Legacy.self, from: data)
            guard (0.5...collisionLimit).contains(old.distance) else { throw CheckpointStore.Failure.invalid }
            let id = Int(old.distance / sectorWidth)
            value = Save(version: 2, playerMeters: old.distance, beaconComplete: old.complete,
                         sectorIDs: Array(max(0, id - 1)...min(2, id + 1)))
        case 2:
            value = try decoder.decode(Save.self, from: data)
        default: throw CheckpointStore.Failure.invalid
        }
        guard (0.5...collisionLimit).contains(value.playerMeters) else { throw CheckpointStore.Failure.invalid }
        let id = Int(value.playerMeters / sectorWidth)
        guard value.sectorIDs == Array(max(0, id - 1)...min(2, id + 1)) else { throw CheckpointStore.Failure.invalid }
        return value
    }

    private var saveState: Save {
        Save(version: 2, playerMeters: distance, beaconComplete: complete,
             sectorIDs: (0...2).filter { window.payload(for: $0) != nil })
    }

    static func checkpointCommand(_ operation: String, directory: URL) async throws -> Data {
        struct Receipt: Encodable {
            let state: Save
            let operationMS: Double
            let pid: Int32
            var submitMS: Double?
        }
        let store = try CheckpointStore(directory: directory)
        let route = try SectorRoute()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let start: Double
        var submitMS: Double?
        switch operation {
        case "restore", "migrate":
            start = CACurrentMediaTime()
            guard let payload = try store.load() else { throw CheckpointStore.Failure.unavailable }
            let value = try decodeSave(payload)
            route.distance = value.playerMeters
            route.complete = value.beaconComplete
            let session = NativeStreetSceneSession(scene: try route.scene())
            guard route.saveState == value, session.snapshot.meshPlacements?.count == value.sectorIDs.count
            else { throw CheckpointStore.Failure.invalid }
            if operation == "migrate" {
                try store.save(encoder.encode(value), validate: { _ = try decodeSave($0) })
            }
        case "autosave":
            let session = NativeStreetSceneSession(scene: try route.scene())
            guard let configuration = EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
                maximumQueuedJobs: 1, maximumOutstandingMemoryBytes: CheckpointWriter.minimumReservation)
            else { throw RenderError.resources }
            let jobs = EngineJobSystem(configuration: configuration)
            let writer = try CheckpointWriter(store: store, jobs: jobs,
                estimatedMemoryBytes: CheckpointWriter.minimumReservation, validate: { _ = try decodeSave($0) })
            for _ in 0..<80 { session.advance(.init(elapsedSeconds: 1.0 / 60, horizontal: 1)) }
            start = CACurrentMediaTime()
            let ticket = try writer.submit(encoder.encode(route.saveState))
            submitMS = (CACurrentMediaTime() - start) * 1000
            for _ in 80..<170 { session.advance(.init(elapsedSeconds: 1.0 / 60, horizontal: 1)) }
            session.advance(.init(elapsedSeconds: 0, action: true))
            do { try await ticket.value() }
            catch {
                await jobs.shutdown()
                throw error
            }
            await jobs.shutdown()
            guard route.sector == 2, route.complete, jobs.metrics.succeededCount == 1,
                  jobs.metrics.reservedMemoryBytes == 0 else { throw RenderError.resources }
        case "middle", "goal", "interrupt":
            let session = NativeStreetSceneSession(scene: try route.scene())
            let goal = operation != "middle"
            for _ in 0..<(goal ? 170 : 80) {
                session.advance(.init(elapsedSeconds: 1.0 / 60, horizontal: 1))
            }
            session.advance(.init(elapsedSeconds: 0, action: true))
            guard route.sector == (goal ? 2 : 1), route.complete == goal else { throw RenderError.resources }
            start = CACurrentMediaTime()
            try store.save(encoder.encode(route.saveState), validate: { _ = try decodeSave($0) },
                           beforePublish: { if operation == "interrupt" { _exit(73) } })
        default: throw RenderError.badCommand("Unknown checkpoint action")
        }
        return try encoder.encode(Receipt(state: route.saveState,
                                          operationMS: (CACurrentMediaTime() - start) * 1000,
                                          pid: getpid(), submitMS: submitMS))
    }
}
