import AegisAssets
import AegisCore
import Foundation

/// One ledger per session. Only the prefetch is optional.
final class RouteResidency {
    static let limit = 64 * 1024 * 1024
    let ledger = ResourceResidencyBudget(limits: ResourceResidencyBudgetLimits(
        maximumDecodePeakEstimatedBytes: limit, maximumStagingEstimatedBytes: limit,
        maximumResidentEstimatedBytes: limit, maximumInFlightRetirementEstimatedBytes: limit,
        maximumTotalEstimatedBytes: limit, maximumTotalLogicalBytes: limit, maximumLiveLeaseCount: 24)!)

    struct Asset: Sendable {
        let mesh: SceneMesh
        let lease: ResourceResidencyLease
    }

    var required: Asset?
    var prefetch: Asset?

    static func decode(_ index: Int, ledger: ResourceResidencyBudget) throws -> Asset {
        guard (0...2).contains(index),
              let url = Bundle.module.url(forResource: "sector-\(index)", withExtension: "mesh.json",
                                          subdirectory: "SectorFixtures") else { throw Failure.missing }
        let mesh = try StaticMeshPack.read(from: url, decodeBudget: ledger, estimatedDecodePeakBytes: 4 << 20)
        let bytes = mesh.logicalByteCount
        guard bytes <= 4096, let size = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: 4096)
        else { throw Failure.missing }
        return Asset(mesh: mesh, lease: try ledger.admit(size, to: .resident))
    }

    enum Failure: Error { case missing, leak }

    func load() throws {
        required = try Self.decode(0, ledger: ledger)
        prefetch = try Self.decode(1, ledger: ledger)
    }

    func checkPressure() throws {
        let before = ledger.snapshot
        let identity = required?.lease
        prefetch = nil
        guard ledger.snapshot.currentEstimatedByteCount == before.currentEstimatedByteCount - 4096,
              required?.lease === identity, required != nil else { throw Failure.leak }
        prefetch = try Self.decode(1, ledger: ledger)
        guard ledger.snapshot.currentEstimatedByteCount == before.currentEstimatedByteCount else { throw Failure.leak }
    }
}
