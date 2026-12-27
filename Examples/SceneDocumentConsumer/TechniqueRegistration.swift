import AegisCore
import AegisMetal
import Darwin
import Foundation
import Metal

struct TechniqueExecutionEvidence: Encodable {
    let selectedTechniqueID: String
    let appliedTechniqueID: String
    let rendererObservedTechniqueID: String
    let selectionReason: String
    let redVisiblePixelCount: Int
    let greenVisiblePixelCount: Int
    let readbackSHA256: String
}

struct ConsumerTechniqueEvidence: Encodable {
    let schemaVersion: Int
    let engineRevision: String
    let workloadID: String
    let fixtureID: String
    let fixtureSHA256: String
    let hardwareScopeID: String
    let evidenceScope: String
    let selected: TechniqueExecutionEvidence
    let fallback: TechniqueExecutionEvidence
    let fallbackReason: String
    let unavailableLODResourceRejected: Bool
    let registration: RegistrationReport
}

/// Registration and draw decisions use the same catalog, including the
/// hardware binding. The outer v1 device field remains a descriptive label.
struct RegistrationReport: Encodable {
    struct Frame: Encodable {
        let registration: TechniqueCatalog.Decision
        let draw: TechniqueCatalog.Decision
        let registeredMeshes, rendererBytes, residentBytes, liveLeases: Int
        let execution: TechniqueExecutionEvidence
        let bgra: Data?
    }

    let schemaVersion = 1
    let deviceBindingSHA256: String
    let residentLimit, fullBytes, lodBytes: Int
    let fullSHA256, lodSHA256: String
    let competingBytes, deniedResidentBytes: Int
    let refusedContexts: [String]
    let frames: [Frame]
    let targetBytes, peakStagingBytes, peakResidentBytes, peakEstimatedBytes, peakLeases: Int
    let finalBytes, finalEstimatedBytes, finalLeases: Int
    let elapsedNanoseconds: UInt64
    let peakRSSBytes: Int
}

/// This sample owns the two asset sets and their visual witnesses. No entry
/// survives the process or authorizes a system-wide quality change.
struct TechniqueRegistration {
    private static let limit = 4 << 20
    private static let fullSet = "mesh.full"
    private static let lodSet = "mesh.full-and-lod"
    private static let fullDraw = "scene.snapshot.full-detail"
    private static let lodDraw = "scene.snapshot.lod.screen-space"
    private static let workload = "scene.document.consumer.lod.synthetic.v1"

    let device: any MTLDevice
    let snapshot: RenderSceneSnapshot
    let width, height: Int
    let full, coarse: SceneRenderMesh
    let group: SceneRenderLODGroup
    let budget: SceneSnapshotRendererBudget
    let revision, fixtureSHA256: String

    func run() throws -> ConsumerTechniqueEvidence {
        let start = DispatchTime.now().uptimeNanoseconds
        let limit = Self.limit
        guard width == 320, height == 180, snapshot.views.count == 1, snapshot.instances.count == 1,
              full.mesh.indices.count == 12, coarse.mesh.indices.count == 3,
              let limits = ResourceResidencyBudgetLimits(
                maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: limit,
                maximumResidentEstimatedBytes: limit, maximumInFlightRetirementEstimatedBytes: 0,
                maximumTotalEstimatedBytes: 2 * limit, maximumTotalLogicalBytes: 2 * limit,
                maximumLiveLeaseCount: 4
              ) else { throw SceneConsumerError.budget }
        let ledger = ResourceResidencyBudget(limits: limits)
        let targets = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: limit)
        let registration = try autoreleasepool {
            let output = try SceneSnapshotRenderTargetSet(
                device: device, colorPixelFormat: .bgra8Unorm_srgb, width: width, height: height,
                allocationBudgetBytes: limit, residencyBudget: targets
            )
            guard let buffer = device.makeBuffer(length: width * height * 4, options: .storageModeShared),
                  output.device === device, output.colorTexture.device === device,
                  output.allocatedByteCount > 0, targets.reservedByteCount >= output.allocatedByteCount,
                  buffer.device === device, device.supportsTextureSampleCount(1)
            else { throw SceneConsumerError.readback }
            return try exercise(ledger: ledger, targets: output, readback: buffer, start: start)
        }
        guard targets.reservedByteCount == 0 else { throw SceneConsumerError.invalidTechniqueEvidence }
        let fallback = registration.frames[1]
        return ConsumerTechniqueEvidence(
            schemaVersion: 1, engineRevision: revision, workloadID: Self.workload,
            fixtureID: "scene-document-consumer-lod-v1", fixtureSHA256: fixtureSHA256,
            hardwareScopeID: device.name, evidenceScope: "engine_owned_synthetic_candidate_consumer",
            selected: registration.frames[0].execution, fallback: fallback.execution,
            fallbackReason: fallback.draw.reason.rawValue,
            unavailableLODResourceRejected: fallback.draw.rejections == [
                .unavailableResource("consumer-lod-levels", .unavailable)
            ], registration: registration
        )
    }

    private struct Capture {
        let logicalBytes: Int
        let applied, observed: String
        let red, green: Int
        let hash: String
        let bytes: Data
    }

    private func makeRenderer(set: String, ledger: ResourceResidencyBudget) throws -> SceneSnapshotRenderer {
        guard set == Self.fullSet || set == Self.lodSet else { throw SceneConsumerError.invalidTechniqueEvidence }
        let lod = set == Self.lodSet
        return try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb, meshes: lod ? [full, coarse] : [full],
            budget: budget.chargingUploadStaging(), lodGroups: lod ? [group] : [], sharedBudget: ledger
        )
    }

    private func capture(_ renderer: SceneSnapshotRenderer, draw: String, targets: SceneSnapshotRenderTargetSet,
                         readback: any MTLBuffer) throws -> Capture {
        guard renderer.device === device, renderer.queue.device === device,
              renderer.colorPixelFormat == targets.colorPixelFormat,
              draw == Self.lodDraw || draw == Self.fullDraw else { throw SceneConsumerError.invalidTechniqueEvidence }
        let maximumProjectedErrorPixels: Float? = draw == Self.lodDraw ? 64 : nil
        let rowBytes = width * 4
        let byteCount = rowBytes * height
        // A missed blit must not reuse the previous successful witness.
        memset(readback.contents(), 0xA5, byteCount)
        let frame = try renderer.beginFrame()
        let statistics = try renderer.encode(
            snapshot: snapshot, viewIdentifier: snapshot.views[0].identifier,
            renderTargets: targets, frame: frame, maximumProjectedErrorPixels: maximumProjectedErrorPixels
        )
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: readback, destinationOffset: 0,
                      destinationBytesPerRow: rowBytes, destinationBytesPerImage: byteCount)
        }
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed, statistics.submittedInstances == 1, statistics.drawCalls == 1 else {
            throw SceneConsumerError.invalidTechniqueEvidence
        }
        let pixels = Data(bytes: readback.contents(), count: byteCount)
        var red = 0, green = 0
        for offset in stride(from: 0, to: byteCount, by: 4) {
            let b = Int(pixels[offset]), g = Int(pixels[offset + 1]), r = Int(pixels[offset + 2])
            if r > 32, r > g + 20, r > b + 20 { red += 1 }
            if g > 32, g > r + 20, g > b + 20 { green += 1 }
        }
        let observed: String
        if red > 100, green == 0 { observed = Self.fullDraw }
        else if green > 100, red == 0 { observed = Self.lodDraw }
        else { throw SceneConsumerError.invalidTechniqueEvidence }
        guard observed == draw else { throw SceneConsumerError.invalidTechniqueEvidence }
        return Capture(logicalBytes: renderer.logicalResourceByteCount,
                       applied: maximumProjectedErrorPixels == nil ? Self.fullDraw : Self.lodDraw,
                       observed: observed, red: red, green: green, hash: sha256Hex(pixels), bytes: pixels)
    }

    private func exercise(ledger: ResourceResidencyBudget, targets: SceneSnapshotRenderTargetSet,
                          readback: any MTLBuffer, start: UInt64) throws -> RegistrationReport {
        let invalid = SceneConsumerError.invalidTechniqueEvidence
        let limit = Self.limit
        let includeBytes = ProcessInfo.processInfo.environment["AEGIS_TECHNIQUE_PIXELS"] == "1"

        // These explicit calibrations authorize only this fixture and this process.
        // Alternate green/red through all five frames to expose a stale color target.
        func calibrate(set: String, drawing id: String) throws -> Capture {
            let result = try autoreleasepool {
                let renderer = try makeRenderer(set: set, ledger: ledger)
                let frame = try capture(renderer, draw: id, targets: targets, readback: readback)
                guard withExtendedLifetime(renderer, { ledger.snapshot.resident.logicalByteCount }) == frame.logicalBytes
                else { throw invalid }
                return frame
            }
            guard ledger.snapshot.liveLeaseCount == 0 else { throw invalid }
            return result
        }
        let reduced = try calibrate(set: Self.lodSet, drawing: Self.lodDraw)
        let required = try calibrate(set: Self.fullSet, drawing: Self.fullDraw)
        guard required.logicalBytes > 0, required.logicalBytes < reduced.logicalBytes,
              reduced.logicalBytes <= limit, required.hash != reduced.hash else { throw invalid }

        let deviceKey = "\(device.registryID)|\(ProcessInfo.processInfo.operatingSystemVersionString)"
        let binding = sha256Hex(Data(deviceKey.utf8))
        let scope = sha256Hex(Data("registration-v1|\(revision)|\(fixtureSHA256)|\(binding)".utf8))
        let catalog = try makeCatalog(scope: scope, fullBytes: required.logicalBytes, lodBytes: reduced.logicalBytes)

        // Both calibrations exercised this API, sample count, pixel format, queue,
        // target and readback on this device. A successful probe is not a lease.
        func select(_ id: String, lodAvailable: Bool, fault: String? = nil) -> TechniqueCatalog.Decision {
            let queue: TechniqueCatalog.Fact = fault == "queue" ? .failed : .available
            let lod: TechniqueCatalog.Fact = lodAvailable ? .available : .unavailable
            let facts = TechniqueCatalog.Environment(
                engineRevision: fault == "revision" ? "stale" : revision,
                workloadID: fault == "workload" ? "other" : Self.workload,
                hardwareScopeID: fault == "hardware" ? "other" : scope,
                apiAvailability: ["snapshot": fault == "api" ? .unavailable : .available],
                deviceAvailability: fault == "device" ? .unavailable : .available,
                deviceSupport: ["bgra8-srgb": fault == "format" ? .unknown : .supported],
                commandQueueAvailability: queue,
                resourceAvailability: ["queue": queue, "targets": fault == "targets" ? .failed : .available,
                                       "readback": fault == "readback" ? .unknown : .available,
                                       "registration": lod, "consumer-lod-levels": lod]
            )
            return catalog.select(preferences: [id], environment: facts)
        }
        let faults = ["revision", "workload", "hardware", "api", "device", "format", "queue", "targets", "readback"]
        for fault in faults {
            for id in [Self.lodSet, Self.lodDraw] {
                let refusal = select(id, lodAvailable: true, fault: fault)
                guard refusal.reason == .noSelectableTechnique, refusal.selectedID == nil,
                      refusal.rejections.count == 2 else { throw invalid }
            }
        }

        var deniedBytes = 0
        func submit() throws -> RegistrationReport.Frame {
            let before = ledger.snapshot
            let result = try autoreleasepool {
                var registration = select(Self.lodSet, lodAvailable: true)
                guard let proposed = registration.selectedID, proposed == Self.lodSet else { throw invalid }
                let renderer: SceneSnapshotRenderer
                do {
                    renderer = try makeRenderer(set: proposed, ledger: ledger)
                } catch ResourceResidencyBudgetError.phaseBudgetExceeded(.resident, let bytes, let cap) {
                    // Only the known, one-byte contention case is recoverable here.
                    // Invalid inputs, upload failures and unrelated limits propagate.
                    guard cap == limit, bytes == limit + 1, deniedBytes == 0, ledger.snapshot == before,
                          bytes == before.resident.estimatedByteCount + reduced.logicalBytes else { throw invalid }
                    deniedBytes = bytes
                    registration = select(Self.lodSet, lodAvailable: false)
                    guard let fallback = registration.selectedID, fallback == Self.fullSet,
                          registration.rejections == [.unavailableResource("registration", .unavailable)]
                    else { throw invalid }
                    renderer = try makeRenderer(set: fallback, ledger: ledger)
                }

                let lod = registration.selectedID == Self.lodSet
                let reference = lod ? reduced : required
                let during = ledger.snapshot
                guard during.liveLeaseCount == before.liveLeaseCount + 1,
                      during.resident.logicalByteCount == before.resident.logicalByteCount + reference.logicalBytes,
                      during.currentEstimatedByteCount == during.resident.logicalByteCount,
                      renderer.logicalResourceByteCount == reference.logicalBytes else { throw invalid }
                let decision = select(Self.lodDraw, lodAvailable: lod)
                guard let id = decision.selectedID, id == reference.observed else { throw invalid }
                let frame = try capture(renderer, draw: id, targets: targets, readback: readback)
                guard frame.bytes == reference.bytes, withExtendedLifetime(renderer, { ledger.snapshot }) == during
                else { throw invalid }
                let execution = TechniqueExecutionEvidence(
                    selectedTechniqueID: id, appliedTechniqueID: frame.applied,
                    rendererObservedTechniqueID: frame.observed, selectionReason: decision.reason.rawValue,
                    redVisiblePixelCount: frame.red, greenVisiblePixelCount: frame.green, readbackSHA256: frame.hash
                )
                return RegistrationReport.Frame(
                    registration: registration, draw: decision, registeredMeshes: lod ? 2 : 1,
                    rendererBytes: frame.logicalBytes, residentBytes: during.resident.logicalByteCount,
                    liveLeases: during.liveLeaseCount, execution: execution, bgra: includeBytes ? frame.bytes : nil
                )
            }
            let after = ledger.snapshot
            guard after.liveLeaseCount == before.liveLeaseCount,
                  after.currentLogicalByteCount == before.currentLogicalByteCount,
                  after.currentEstimatedByteCount == before.currentEstimatedByteCount else { throw invalid }
            return result
        }
        let selected = try submit()
        let competingBytes = limit - reduced.logicalBytes + 1
        guard let estimate = ResourceResidencyEstimate(logicalByteCount: competingBytes,
                                                       estimatedByteCount: competingBytes) else { throw invalid }
        func whileContended() throws -> RegistrationReport.Frame {
            let lease = try ledger.admit(estimate, to: .resident)
            defer { ledger.release(lease) }
            return try submit()
        }
        let fallback = try whileContended()
        guard deniedBytes == limit + 1, ledger.snapshot.liveLeaseCount == 0,
              fallback.registration.selectedID == Self.fullSet else { throw invalid }
        let recovered = try submit()
        let final = ledger.snapshot
        var usage = rusage()
        guard selected.execution.readbackSHA256 == recovered.execution.readbackSHA256,
              selected.execution.readbackSHA256 == reduced.hash, final.currentLogicalByteCount == 0,
              final.currentEstimatedByteCount == 0, final.liveLeaseCount == 0,
              final.staging.peakEstimatedByteCount > 0, final.peakLiveLeaseCount == 3,
              getrusage(RUSAGE_SELF, &usage) == 0 else { throw invalid }
        return RegistrationReport(
            deviceBindingSHA256: binding, residentLimit: limit,
            fullBytes: required.logicalBytes, lodBytes: reduced.logicalBytes,
            fullSHA256: required.hash, lodSHA256: reduced.hash,
            competingBytes: competingBytes, deniedResidentBytes: deniedBytes,
            refusedContexts: faults, frames: [selected, fallback, recovered],
            targetBytes: targets.allocatedByteCount, peakStagingBytes: final.staging.peakEstimatedByteCount,
            peakResidentBytes: final.resident.peakLogicalByteCount, peakEstimatedBytes: final.peakEstimatedByteCount,
            peakLeases: final.peakLiveLeaseCount, finalBytes: final.currentLogicalByteCount,
            finalEstimatedBytes: final.currentEstimatedByteCount, finalLeases: final.liveLeaseCount,
            elapsedNanoseconds: DispatchTime.now().uptimeNanoseconds - start, peakRSSBytes: usage.ru_maxrss
        )
    }

    private func makeCatalog(scope: String, fullBytes: Int, lodBytes: Int) throws -> TechniqueCatalog {
        // Registration cost is calibrated logical bytes. Draw cost and benefit
        // use fixture index counts in triangles, never a fabricated GPU time.
        let complete = full.mesh.indices.count / 3, reduced = coarse.mesh.indices.count / 3
        func row(_ id: String, cost: Int, extra: [String] = [], dependencies: [String] = [],
                 fallback: String? = nil) throws -> TechniqueCatalog.Technique {
            guard let evidence = TechniqueCatalog.Measurement(
                engineRevision: revision, workloadID: Self.workload, hardwareScopeID: scope,
                cost: Double(cost), benefit: fallback == nil ? 0 : Double(complete - reduced)
            ) else { throw SceneConsumerError.invalidTechniqueEvidence }
            return .init(id: id, qualification: .qualified, requiredAPIs: ["snapshot"],
                         requiredDeviceFeatures: ["bgra8-srgb"],
                         requiredResources: ["queue", "targets", "readback"] + extra,
                         dependencies: dependencies, qualificationEvidence: evidence, fallbackID: fallback)
        }
        return try TechniqueCatalog([
            row(Self.fullSet, cost: fullBytes),
            row(Self.lodSet, cost: lodBytes, extra: ["registration"], fallback: Self.fullSet),
            row(Self.fullDraw, cost: complete, dependencies: [Self.fullSet]),
            row(Self.lodDraw, cost: reduced, extra: ["consumer-lod-levels"],
                dependencies: [Self.lodSet], fallback: Self.fullDraw)
        ])
    }
}
