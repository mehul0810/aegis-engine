import AegisCore
import Metal
import Foundation

/// Bounded lifetime tracking for mutable registered meshes. Call from one executor.
/// At most one submitted command from each of two renderer generations can be live.
/// The byte budget covers logical registered mesh resources, separately from render targets.
package final class StreetMeshReplacementSession {
    package enum Rejection: Error, Equatable {
        case meshBudgetExceeded, entryLimit, duplicateHandle, unknownHandle, staleRevision
        case retiredGenerationBusy, activeGenerationBusy, invalidCommand, invalidFrame
    }

    private let device: any MTLDevice
    private let layout: StreetLayout
    private let budgetBytes: Int
    private var renderer: StreetRenderer
    private var activeBytes: Int
    private var tableBudgetBytes: Int
    private var meshCharges: [SceneMeshResourceTable.Handle: Int]
    private typealias Leases = [SceneMeshResourceTable.Handle: ResourceResidencyLease]
    private let residencyBudget: ResourceResidencyBudget?
    private var activeCommand: Submission?
    private var retired: (submission: Submission, bytes: Int)?

    package convenience init(device: any MTLDevice, layout: StreetLayout, table: SceneMeshResourceTable,
                             budgetBytes: Int, residencyBudget: ResourceResidencyBudget? = nil) throws {
        guard table.estimatedLogicalBytes <= budgetBytes else { throw Rejection.meshBudgetExceeded }
        let leases = try Self.reserve(table, in: residencyBudget)
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                          layout: layout, meshTable: table.enablingOffscreenReplacement())
        self.init(renderer: renderer, layout: layout, table: table, budgetBytes: budgetBytes,
                  residencyBudget: residencyBudget, leases: leases)
    }

    /// Adoption charges the existing table. Only subsequent uploads can be preflighted here.
    package convenience init(renderer: StreetRenderer, layout: StreetLayout, table: SceneMeshResourceTable,
                             budgetBytes: Int, residencyBudget: ResourceResidencyBudget? = nil) throws {
        guard table.estimatedLogicalBytes <= budgetBytes else { throw Rejection.meshBudgetExceeded }
        guard renderer.meshResidencyLeases == nil else { throw Rejection.activeGenerationBusy }
        let leases = try Self.reserve(table, in: residencyBudget)
        self.init(renderer: renderer, layout: layout, table: table, budgetBytes: budgetBytes,
                  residencyBudget: residencyBudget, leases: leases)
    }

    private init(renderer: StreetRenderer, layout: StreetLayout, table: SceneMeshResourceTable,
                 budgetBytes: Int, residencyBudget: ResourceResidencyBudget?, leases: Leases?) {
        self.renderer = renderer
        device = renderer.device
        self.layout = layout
        self.budgetBytes = budgetBytes
        self.residencyBudget = residencyBudget
        renderer.meshResidencyLeases = leases
        activeBytes = table.estimatedLogicalBytes
        tableBudgetBytes = table.logicalByteBudget
        meshCharges = Self.charges(for: table)
    }

    private static func reserve(_ table: SceneMeshResourceTable, in budget: ResourceResidencyBudget?) throws -> Leases? {
        guard let budget else { return nil }
        var leases: Leases = [:]
        for entry in table.entries {
            leases[entry.handle] = try reserve(SceneMeshResourceTable.logicalBytes(for: entry.mesh), in: budget)
        }
        return leases
    }

    private static func reserve(_ bytes: Int, in budget: ResourceResidencyBudget) throws -> ResourceResidencyLease {
        guard let estimate = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: bytes) else {
            throw Rejection.meshBudgetExceeded
        }
        do { return try budget.admit(estimate, to: .resident) }
        catch { throw Rejection.meshBudgetExceeded }
    }

    /// Run only after all fallible upload work and before the renderer publishes its mutation.
    private func prepareRetirement(_ handle: SceneMeshResourceTable.Handle? = nil) throws {
        guard let residencyBudget, let leases = renderer.meshResidencyLeases, activeCommand != nil else { return }
        let retiring: [ResourceResidencyLease]
        if let handle {
            guard let lease = leases[handle] else { throw Rejection.unknownHandle }
            retiring = [lease]
        } else {
            retiring = Array(leases.values)
        }
        guard (try? residencyBudget.retireResidents(retiring)) == true else { throw Rejection.meshBudgetExceeded }
    }

    package var meshRevision: StreetRenderer.MeshRevision { renderer.meshRevision }
    package func matches(_ revision: StreetRenderer.MeshRevision) -> Bool { renderer.matches(revision) }
    package func meshGeneration(for handle: SceneMeshResourceTable.Handle) -> StreetRenderer.MeshGeneration? {
        renderer.meshGeneration(for: handle)
    }
    package func matches(_ generation: StreetRenderer.MeshGeneration) -> Bool { renderer.matches(generation) }
    package var liveMeshPipelines: SceneMeshPipelineStatistics { renderer.liveMeshPipelines }
    package var lastColorSubmission: StreetRenderer.ColorSubmission { renderer.lastColorSubmission }
    package var installedHandles: Set<SceneMeshResourceTable.Handle> { Set(meshCharges.keys) }

    package func canSubmit() -> Bool {
        collectFinishedCommands()
        return activeCommand == nil
    }

    /// A replacement must wait for both the current submission and any older retained
    /// generation to retire before staging more resources.
    package func canReplaceMesh() -> Bool {
        collectFinishedCommands()
        return activeCommand == nil && retired == nil
    }

    /// Claim a retaining, encoded command immediately before its owner commits it.
    package func trackSubmission(_ command: any MTLCommandBuffer) throws {
        try validateCommand(command)
        activeCommand = Submission(command, leases: renderer.meshResidencyLeases)
    }

    private func validateCommand(_ command: any MTLCommandBuffer) throws {
        guard canSubmit() else { throw Rejection.activeGenerationBusy }
        guard command.commandQueue === renderer.queue, command.status == .notEnqueued,
              command.retainedReferences else { throw Rejection.invalidCommand }
    }

    package func logicalBytesInUse() -> Int {
        collectFinishedCommands()
        return activeBytes + (retired?.bytes ?? 0)
    }

    /// Budget for both tables while the candidate uploads, even when the current renderer is idle.
    /// A failed upload leaves the current renderer and its pending work available.
    package func replace(with table: SceneMeshResourceTable,
                         expecting revision: StreetRenderer.MeshRevision? = nil) throws {
        if let revision, !matches(revision) { throw Rejection.staleRevision }
        collectFinishedCommands()
        guard retired == nil else { throw Rejection.retiredGenerationBusy }
        guard table.estimatedLogicalBytes <= budgetBytes - activeBytes else {
            throw Rejection.meshBudgetExceeded
        }
        let leases = try Self.reserve(table, in: residencyBudget)
        let replacement = try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                             layout: layout, meshTable: table.enablingOffscreenReplacement())
        replacement.meshResidencyLeases = leases
        try prepareRetirement()
        retireActiveCommand(bytes: activeBytes)
        renderer = replacement
        activeBytes = table.estimatedLogicalBytes
        tableBudgetBytes = table.logicalByteBudget
        meshCharges = Self.charges(for: table)
    }

    package enum OptionalChange: Equatable {
        case unchanged
        case evicted(SceneMeshResourceTable.Handle)
        case restored(SceneMeshResourceTable.Handle)
    }

    /// Entries are caller-authorized optional details, most important first.
    /// Pass the retained view that must remain drawable. Change at most one mesh
    /// per decision, and keep the same handle-to-payload mapping during recovery.
    package func adjustOptionalMeshes(_ details: SceneMeshResourceTable, protecting view: BoxSceneSnapshot,
                                      pressure: ResourcePressurePolicy.Decision) throws -> OptionalChange {
        if case let .request(limit) = pressure.residencyReduction {
            for entry in details.entries.reversed() {
                guard let bytes = meshCharges[entry.handle], UInt64(bytes) <= limit,
                      view.meshPlacements?.contains(where: { $0.resource == entry.handle }) != true else { continue }
                try evictMesh(entry.handle)
                return .evicted(entry.handle)
            }
        } else if case let .allow(limit) = pressure.optionalAdmission {
            for entry in details.entries where meshCharges[entry.handle] == nil {
                guard UInt64(SceneMeshResourceTable.logicalBytes(for: entry.mesh)) <= limit else { continue }
                try addMesh(entry)
                return .restored(entry.handle)
            }
        }
        return .unchanged
    }

    /// Install a new handle. The charge must fit alongside all active and retired resources.
    package func addMesh(_ entry: SceneMeshResourceTable.Entry,
                         expecting revision: StreetRenderer.MeshRevision? = nil) throws {
        if let revision, !matches(revision) { throw Rejection.staleRevision }
        collectFinishedCommands()
        guard meshCharges[entry.handle] == nil else { throw Rejection.duplicateHandle }
        guard meshCharges.count < SceneMeshResourceTable.maximumEntries else { throw Rejection.entryLimit }
        let charge = SceneMeshResourceTable.logicalBytes(for: entry.mesh)
        guard uploadFits(charge, keeping: activeBytes) else { throw Rejection.meshBudgetExceeded }
        let lease = try residencyBudget.map { try Self.reserve(charge, in: $0) }
        try renderer.addRegisteredMesh(entry)
        renderer.meshResidencyLeases?[entry.handle] = lease
        meshCharges[entry.handle] = charge
        activeBytes += charge
    }

    /// Remove the handle for future encodes. A pending command keeps its old resources and charge.
    package func evictMesh(_ handle: SceneMeshResourceTable.Handle,
                           expectingGeneration generation: StreetRenderer.MeshGeneration? = nil) throws {
        if let generation, generation.handle != handle || !matches(generation) {
            throw Rejection.staleRevision
        }
        collectFinishedCommands()
        guard retired == nil else { throw Rejection.retiredGenerationBusy }
        guard let charge = meshCharges[handle] else { throw Rejection.unknownHandle }
        try renderer.evictRegisteredMesh(handle) { try prepareRetirement(handle) }
        renderer.meshResidencyLeases?.removeValue(forKey: handle)
        retireActiveCommand(bytes: charge)
        meshCharges.removeValue(forKey: handle)
        activeBytes -= charge
    }

    /// Upload one existing handle and preserve the other installed resources and queue.
    /// A cancelled work item vetoes publication after upload. Never run its body here.
    package func replaceMesh(with entry: SceneMeshResourceTable.Entry, cancellation: DispatchWorkItem? = nil,
                             indexAllocation: StreetRenderer.IndexAllocation = .device,
                             expecting revision: StreetRenderer.MeshRevision? = nil,
                             expectingGeneration generation: StreetRenderer.MeshGeneration? = nil) throws {
        if let revision, !matches(revision) { throw Rejection.staleRevision }
        if let generation, generation.handle != entry.handle || !matches(generation) {
            throw Rejection.staleRevision
        }
        collectFinishedCommands()
        guard retired == nil else { throw Rejection.retiredGenerationBusy }
        guard let oldCharge = meshCharges[entry.handle] else { throw Rejection.unknownHandle }
        let newCharge = SceneMeshResourceTable.logicalBytes(for: entry.mesh)
        let unchangedBytes = activeBytes - oldCharge
        guard uploadFits(newCharge, keeping: unchangedBytes) else {
            throw Rejection.meshBudgetExceeded
        }
        let lease = try residencyBudget.map { try Self.reserve(newCharge, in: $0) }
        try renderer.replaceRegisteredMesh(entry, indexAllocation: indexAllocation) {
            guard cancellation?.isCancelled != true else { throw CancellationError() }
            try prepareRetirement(entry.handle)
        }
        renderer.meshResidencyLeases?[entry.handle] = lease
        retireActiveCommand(bytes: oldCharge)
        meshCharges[entry.handle] = newCharge
        activeBytes = unchangedBytes + newCharge
    }

    private func uploadFits(_ newCharge: Int, keeping activeCharge: Int) -> Bool {
        newCharge <= budgetBytes - activeBytes - (retired?.bytes ?? 0)
            && newCharge <= tableBudgetBytes - activeCharge
    }

    private static func charges(for table: SceneMeshResourceTable) -> [SceneMeshResourceTable.Handle: Int] {
        Dictionary(uniqueKeysWithValues: table.entries.map { ($0.handle, SceneMeshResourceTable.logicalBytes(for: $0.mesh)) })
    }

    private func retireActiveCommand(bytes: Int) {
        if let activeCommand { retired = (activeCommand, bytes) }
        activeCommand = nil
    }

    package func makeCommandBuffer() -> (any MTLCommandBuffer)? {
        renderer.queue.makeCommandBuffer()
    }

    /// Commit an SDR offscreen readback. The caller owns the bindings and must keep them
    /// exclusive to this frame until completion.
    package func submit(_ scene: BoxSceneSnapshot, to targets: StreetOffscreenBindings,
                        command: any MTLCommandBuffer) throws {
        try validateCommand(command)
        guard targets.output.device === device, targets.radiance == nil,
              renderer.encode(snapshot: scene, aspect: Float(targets.output.width) / Float(targets.output.height),
                              pass: targets.makeScenePass(), command: command) else {
            throw Rejection.invalidFrame
        }
        try targets.encodeReadback(command)
        activeCommand = Submission(command, leases: renderer.meshResidencyLeases)
        command.commit()
    }

    private func collectFinishedCommands() {
        if activeCommand?.finished == true { activeCommand = nil }
        if retired?.submission.finished == true { retired = nil }
    }

    /// The command holds only a bounded snapshot of lease references, never the session.
    /// Polling and Metal completion can race, so both paths clear the same snapshot.
    private struct Submission {
        let command: any MTLCommandBuffer
        private let hold: Hold?

        init(_ command: any MTLCommandBuffer, leases: Leases?) {
            self.command = command
            if let leases, !leases.isEmpty {
                let hold = Hold(leases)
                self.hold = hold
                command.addCompletedHandler { _ in hold.finish() }
            } else {
                hold = nil
            }
        }

        var finished: Bool {
            guard command.status == .completed || command.status == .error else { return false }
            hold?.finish()
            return true
        }

        private final class Hold: @unchecked Sendable {
            private let lock = NSLock()
            private var leases: Leases?
            init(_ leases: Leases) { self.leases = leases }
            func finish() { lock.withLock { leases = nil } }
        }
    }
}
