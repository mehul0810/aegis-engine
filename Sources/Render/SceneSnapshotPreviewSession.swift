import AegisCore
import Foundation
import Metal

/// Opt-in manual preview for ordinary generic scene snapshots. A consuming
/// game owns cooked assets, frame targets, scene state and input. The existing
/// immutable renderer is replaced at an idle frame boundary, not mutated.
@MainActor
public final class SceneSnapshotPreviewSession {
    public struct Revision: Equatable, Sendable {
        fileprivate let owner: UUID
        public let generation: UInt64
    }

    public enum Failure: Error, Equatable, Sendable {
        case invalidFrameLimit, closed, staleRevision, framesBusy, unknownMesh, revisionExhausted
    }

    private let device: any MTLDevice
    private let color: MTLPixelFormat
    private let budget: SceneSnapshotRendererBudget
    private let sharedBudget: ResourceResidencyBudget
    private let lodGroups: [SceneRenderLODGroup]
    private let owner = UUID()
    private let maximumPendingFrames: Int
    private var inputs: [SceneRenderMesh]
    private var renderer: SceneSnapshotRenderer?
    private var pending: [SceneSnapshotFrame] = []
    private var generation: UInt64 = 1

    public var revision: Revision { Revision(owner: owner, generation: generation) }
    public var logicalRendererBytes: Int { renderer?.logicalResourceByteCount ?? 0 }

    public init(device: any MTLDevice, color: MTLPixelFormat, meshes: [SceneRenderMesh],
                budget: SceneSnapshotRendererBudget = .standard,
                sharedBudget: ResourceResidencyBudget, lodGroups: [SceneRenderLODGroup] = [],
                maximumPendingFrames: Int = 2) throws {
        guard (1...3).contains(maximumPendingFrames) else { throw Failure.invalidFrameLimit }
        let renderer = try SceneSnapshotRenderer(device: device, color: color, meshes: meshes,
            budget: budget, lodGroups: lodGroups, sharedBudget: sharedBudget)
        self.device = device
        self.color = color
        self.inputs = meshes
        self.budget = budget
        self.sharedBudget = sharedBudget
        self.lodGroups = lodGroups
        self.maximumPendingFrames = maximumPendingFrames
        self.renderer = renderer
    }

    /// Direct-pass preview path only. The caller must keep the target pass
    /// resources exclusive to this submission until GPU retirement. A frame
    /// is returned already submitted so callers can observe its real status.
    @discardableResult
    public func submit(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                       pass: MTLRenderPassDescriptor, presenting drawable: (any MTLDrawable)? = nil,
                       expecting expected: Revision) throws -> SceneSnapshotFrame {
        guard let renderer else { throw Failure.closed }
        guard expected == revision else { throw Failure.staleRevision }
        try collectRetired()
        guard pending.count < maximumPendingFrames else { throw Failure.framesBusy }
        let frame = try renderer.beginFrame()
        do {
            try renderer.encode(snapshot: snapshot, viewIdentifier: viewIdentifier, pass: pass, frame: frame)
            if let drawable { try frame.present(drawable) }
            try frame.submit()
            pending.append(frame)
            return frame
        } catch {
            frame.abandon()
            throw error
        }
    }

    /// Replace exactly one registered mesh identity after every prior frame
    /// retires. Preserve the other mesh inputs and renderer settings. Both
    /// complete renderer generations must fit the same shared ledger during
    /// staging; a refused build never publishes or invalidates the last good
    /// revision. The game retains simulation state and rebuilds no snapshot.
    @discardableResult
    public func replaceMesh(_ mesh: SceneMesh, identifier: SceneRenderIdentifier,
                            expecting expected: Revision) throws -> Revision {
        guard renderer != nil else { throw Failure.closed }
        guard expected == revision else { throw Failure.staleRevision }
        guard let index = inputs.firstIndex(where: { $0.identifier == identifier }) else { throw Failure.unknownMesh }
        if inputs[index].mesh == mesh { return revision }
        try collectRetired()
        guard pending.isEmpty else { throw Failure.framesBusy }
        guard generation < UInt64.max else { throw Failure.revisionExhausted }
        var next = inputs
        let previous = inputs[index]
        var replacement = SceneRenderMesh(identifier: identifier, mesh: mesh, vertexTarget: previous.vertexTarget)
        replacement.surface = previous.surface
        next[index] = replacement
        let candidate = try SceneSnapshotRenderer(device: device, color: color, meshes: next,
            budget: budget, lodGroups: lodGroups, sharedBudget: sharedBudget)
        // All admission and GPU allocation finished before swapping owner and
        // generation. No callback or fallible operation follows publication.
        inputs = next
        renderer = candidate
        generation += 1
        return revision
    }

    /// Non-blocking with respect to unfinished commands. A terminal command's
    /// receipt waits for its existing resource-retirement barrier.
    public func collectRetired() throws {
        var retained: [SceneSnapshotFrame] = []
        for frame in pending {
            if frame.status == .completed || frame.status == .error {
                // Every pending frame has successfully submitted. The existing
                // waiter handles submitted/retiring/completed states and does
                // not throw a GPU command's error (the frame exposes that
                // separately). In particular, .error must retire too.
                try frame.waitUntilCompleted()
            } else {
                retained.append(frame)
            }
        }
        pending = retained
    }

    /// Refuse close while work remains in flight. Idempotent after retirement.
    public func close() throws {
        guard renderer != nil else { return }
        try collectRetired()
        guard pending.isEmpty else { throw Failure.framesBusy }
        renderer = nil
        inputs.removeAll(keepingCapacity: false)
    }
}
