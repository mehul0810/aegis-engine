import AegisCore
import AegisMetal
import AegisPlatform
import Dispatch
import Metal

struct StreamedSectorReport: Encodable {
    struct Timing: Encodable {
        let samples: Int
        let medianMS: Double
        let p95MS: Double
        let maximumMS: Double

        init?(_ values: [Double]) {
            guard let stats = FrameStatistics(milliseconds: values) else { return nil }
            samples = values.count
            medianMS = stats.medianMilliseconds
            p95MS = stats.p95Milliseconds
            maximumMS = stats.maxMilliseconds
        }
    }

    struct Phase: Encodable {
        let name: String
        let logicalMeshBytes: Int
        let installedMeshes: Int
        let installedMeshHandles: [UInt16]
        let memory: MetalMemorySample
        let gpuCommandMS: Double?
        let routeFrameId: String?
        let readbackSHA256: String?
    }

    /// Emitted after the replay's mesh stream and renderer have both been released.
    struct Teardown: Encodable {
        let afterRouteFrameId: String
        let memory: MetalMemorySample
    }

    let schemaVersion = 2
    let evidenceScope = "synthetic"
    let device: String
    let width: Int
    let height: Int
    let cycles: Int
    let budgetBytes: Int
    let peakLogicalMeshBytes: Int
    let goalPackChangedPixels: Int?
    let firstCellChangedPixels: Int?
    let firstCellSHA: String?
    let firstCellControlSHA: String?
    let goalCellSHA: String?
    let goalCellControlSHA: String?
    let firstCellUnrelatedSHA: String?
    let goalCellUnrelatedSHA: String?
    let firstCellIsolatedSHA: String?
    let goalCellIsolatedSHA: String?
    let updateCPU: [String: Timing]
    let loadSettlementWall: Timing?
    let phases: [Phase]
    let resetRestoresPixels: Bool
    var afterTeardown: Teardown?
}

struct StreamedSectorMeasurements {
    private var updates: [String: [Double]] = [:]
    private(set) var peakLogicalMeshBytes = 0
    private(set) var loadSettlements: [Double] = []
    private(set) var phases: [StreamedSectorReport.Phase] = []

    mutating func recordUpdate(_ milliseconds: Double, change: NativeStreetMeshStream.ChangeResult, logicalMeshBytes: Int) {
        peakLogicalMeshBytes = max(peakLogicalMeshBytes, logicalMeshBytes)
        let category: String
        switch change {
        case .unchanged: category = "withoutMutation"
        case .added: category = "withUpload"
        case .evicted: category = "withEviction"
        case .stillReferenced, .uploadFailed, .rejected: category = "mutationNotApplied"
        }
        updates[category, default: []].append(milliseconds)
    }

    mutating func recordLoadSettlement(_ milliseconds: Double) { loadSettlements.append(milliseconds) }

    mutating func recordPhase(_ name: String, memory: MetalMemorySample, logicalMeshBytes: Int,
                              installedHandles: Set<SceneMeshResourceTable.Handle>,
                              gpuCommandMS: Double? = nil, routeFrameId: String? = nil, readbackSHA256: String? = nil) {
        phases.append(.init(name: name, logicalMeshBytes: logicalMeshBytes, installedMeshes: installedHandles.count,
                            installedMeshHandles: installedHandles.map(\.rawValue).sorted(),
                            memory: memory, gpuCommandMS: gpuCommandMS,
                            routeFrameId: routeFrameId, readbackSHA256: readbackSHA256))
    }

    func report(device: String, width: Int, height: Int, cycles: Int, budgetBytes: Int,
                goalPackChangedPixels: Int?, firstCellChangedPixels: Int? = nil,
                firstCellSHA: String? = nil, firstCellControlSHA: String? = nil,
                goalCellSHA: String? = nil, goalCellControlSHA: String? = nil,
                firstCellUnrelatedSHA: String? = nil, goalCellUnrelatedSHA: String? = nil,
                firstCellIsolatedSHA: String? = nil, goalCellIsolatedSHA: String? = nil) -> StreamedSectorReport {
        .init(device: device, width: width, height: height, cycles: cycles, budgetBytes: budgetBytes,
              peakLogicalMeshBytes: peakLogicalMeshBytes, goalPackChangedPixels: goalPackChangedPixels,
              firstCellChangedPixels: firstCellChangedPixels,
              firstCellSHA: firstCellSHA, firstCellControlSHA: firstCellControlSHA,
              goalCellSHA: goalCellSHA, goalCellControlSHA: goalCellControlSHA,
              firstCellUnrelatedSHA: firstCellUnrelatedSHA, goalCellUnrelatedSHA: goalCellUnrelatedSHA,
              firstCellIsolatedSHA: firstCellIsolatedSHA, goalCellIsolatedSHA: goalCellIsolatedSHA,
              updateCPU: updates.compactMapValues(StreamedSectorReport.Timing.init),
              loadSettlementWall: .init(loadSettlements), phases: phases, resetRestoresPixels: true)
    }

    static func milliseconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
}
