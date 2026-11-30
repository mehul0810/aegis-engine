import AegisCore
import Metal

/// Offscreen reference for replacing registered mesh resources. Call from one executor.
/// At most one submitted command from each of two renderer generations can be live.
/// The byte budget covers logical registered mesh resources, separately from render targets.
package final class StreetMeshReplacementSession {
    package enum Rejection: Error, Equatable {
        case meshBudgetExceeded, entryLimit, duplicateHandle, unknownHandle
        case retiredGenerationBusy, activeGenerationBusy, invalidCommand, invalidFrame
    }

    private let device: any MTLDevice
    private let layout: StreetLayout
    private let budgetBytes: Int
    private var renderer: StreetRenderer
    private var activeBytes: Int
    private var tableBudgetBytes: Int
    private var meshCharges: [SceneMeshResourceTable.Handle: Int]
    private var activeCommand: (any MTLCommandBuffer)?
    private var retired: (command: any MTLCommandBuffer, bytes: Int)?

    package init(device: any MTLDevice, layout: StreetLayout, table: SceneMeshResourceTable,
                 budgetBytes: Int) throws {
        guard table.estimatedLogicalBytes <= budgetBytes else { throw Rejection.meshBudgetExceeded }
        self.device = device
        self.layout = layout
        self.budgetBytes = budgetBytes
        activeBytes = table.estimatedLogicalBytes
        tableBudgetBytes = table.logicalByteBudget
        meshCharges = Self.charges(for: table)
        renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                      layout: layout, meshTable: table.enablingOffscreenReplacement())
    }

    package func logicalBytesInUse() -> Int {
        collectFinishedCommands()
        return activeBytes + (retired?.bytes ?? 0)
    }

    /// Budget for both tables while the candidate uploads, even when the current renderer is idle.
    /// A failed upload leaves the current renderer and its pending work available.
    package func replace(with table: SceneMeshResourceTable) throws {
        collectFinishedCommands()
        guard retired == nil else { throw Rejection.retiredGenerationBusy }
        guard table.estimatedLogicalBytes <= budgetBytes - activeBytes else {
            throw Rejection.meshBudgetExceeded
        }
        let replacement = try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                             layout: layout, meshTable: table.enablingOffscreenReplacement())
        retireActiveCommand(bytes: activeBytes)
        renderer = replacement
        activeBytes = table.estimatedLogicalBytes
        tableBudgetBytes = table.logicalByteBudget
        meshCharges = Self.charges(for: table)
    }

    /// Install a new handle. The charge must fit alongside all active and retired resources.
    package func addMesh(_ entry: SceneMeshResourceTable.Entry) throws {
        collectFinishedCommands()
        guard meshCharges[entry.handle] == nil else { throw Rejection.duplicateHandle }
        guard meshCharges.count < SceneMeshResourceTable.maximumEntries else { throw Rejection.entryLimit }
        let charge = SceneMeshResourceTable.logicalBytes(for: entry.mesh)
        guard uploadFits(charge, keeping: activeBytes) else { throw Rejection.meshBudgetExceeded }
        try renderer.addRegisteredMesh(entry)
        meshCharges[entry.handle] = charge
        activeBytes += charge
    }

    /// Remove the handle for future encodes. A pending command keeps its old resources and charge.
    package func evictMesh(_ handle: SceneMeshResourceTable.Handle) throws {
        collectFinishedCommands()
        guard retired == nil else { throw Rejection.retiredGenerationBusy }
        guard let charge = meshCharges[handle] else { throw Rejection.unknownHandle }
        try renderer.evictRegisteredMesh(handle)
        retireActiveCommand(bytes: charge)
        meshCharges.removeValue(forKey: handle)
        activeBytes -= charge
    }

    /// Upload one existing handle and preserve the other installed resources and queue.
    package func replaceMesh(with entry: SceneMeshResourceTable.Entry) throws {
        collectFinishedCommands()
        guard retired == nil else { throw Rejection.retiredGenerationBusy }
        guard let oldCharge = meshCharges[entry.handle] else { throw Rejection.unknownHandle }
        let newCharge = SceneMeshResourceTable.logicalBytes(for: entry.mesh)
        let unchangedBytes = activeBytes - oldCharge
        guard uploadFits(newCharge, keeping: unchangedBytes) else {
            throw Rejection.meshBudgetExceeded
        }
        try renderer.replaceRegisteredMesh(entry)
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
        collectFinishedCommands()
        guard activeCommand == nil else { throw Rejection.activeGenerationBusy }
        guard command.commandQueue === renderer.queue, command.status == .notEnqueued,
              command.retainedReferences else { throw Rejection.invalidCommand }
        guard targets.output.device === device, targets.radiance == nil,
              renderer.encode(snapshot: scene, aspect: Float(targets.output.width) / Float(targets.output.height),
                              pass: targets.makeScenePass(), command: command) else {
            throw Rejection.invalidFrame
        }
        try targets.encodeReadback(command)
        activeCommand = command
        command.commit()
    }

    private func collectFinishedCommands() {
        if let activeCommand, Self.finished(activeCommand) { self.activeCommand = nil }
        if let retired, Self.finished(retired.command) { self.retired = nil }
    }

    private static func finished(_ command: any MTLCommandBuffer) -> Bool {
        command.status == .completed || command.status == .error
    }
}
