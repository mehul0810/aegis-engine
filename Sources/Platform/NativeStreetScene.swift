import AegisCore
import AegisMetal

/// A bounded input sample. The caller can also construct these for headless simulation.
public struct NativeStreetSceneInput: Equatable, Sendable {
    public let elapsedSeconds: Double
    public let horizontal: Float
    public let vertical: Float
    public let action: Bool
    public let reset: Bool

    public init(elapsedSeconds: Double, horizontal: Float = 0, vertical: Float = 0,
                action: Bool = false, reset: Bool = false) {
        self.elapsedSeconds = elapsedSeconds.isFinite ? min(0.1, max(0, elapsedSeconds)) : 0
        self.horizontal = horizontal.isFinite ? min(1, max(-1, horizontal)) : 0
        self.vertical = vertical.isFinite ? min(1, max(-1, vertical)) : 0
        self.action = action
        self.reset = reset
    }
}

/// An explicit scene for the native street host. The host uploads its mesh resources
/// and uses its view instead of running the sample gameplay simulation.
public struct NativeStreetScene: Sendable {
    public typealias Update = @MainActor @Sendable (BoxSceneSnapshot, NativeStreetSceneInput) -> BoxSceneSnapshot?

    /// Stage game-owned changes without publishing them. Commit runs once
    /// after the session accepts the candidate; it must not fail or suspend.
    public struct StagedUpdate: Sendable {
        public let snapshot: BoxSceneSnapshot
        fileprivate let commit: @MainActor @Sendable () -> Void
        public init(snapshot: BoxSceneSnapshot, commit: @escaping @MainActor @Sendable () -> Void) {
            self.snapshot = snapshot
            self.commit = commit
        }
    }
    public typealias StageUpdate = @MainActor @Sendable (BoxSceneSnapshot, NativeStreetSceneInput) -> StagedUpdate?

    package struct SectorBinding: Sendable {
        let handle: SceneMeshResourceTable.Handle
        let manifest: WorldSectorManifest
        package let owner: any AnyObject & Sendable
    }

    /// Bind a loaded mesh to the handle used by the scene without relabeling either
    /// spatial component. The session still checks installation before publication.
    package static func prepareLoadedSector<C: Sendable, W: Sendable>(
        _ loaded: WorldSectorGeneration<SceneMeshResourceTable.Entry, C, W>,
        for request: WorldSectorActivation<SceneMeshResourceTable.Handle, C, W>.Stream.Request,
        relativeTo origin: WorldPosition, maximumAxisOffsetMeters: Double
    ) throws -> WorldSectorActivation<SceneMeshResourceTable.Handle, C, W>.Snapshot? {
        let generation = try WorldSectorGeneration<SceneMeshResourceTable.Handle, C, W>(
            manifest: loaded.manifest, render: .init(manifest: loaded.manifest, payload: loaded.render.payload.handle),
            collision: loaded.collision, walkability: loaded.walkability)
        return WorldSectorActivation<SceneMeshResourceTable.Handle, C, W>.Snapshot(
            generation, for: request, relativeTo: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    /// One proposed view and the complete sector that supplies its active mesh. The
    /// synchronous commit receives the very same snapshot retained for the GPU command.
    package struct SectorUpdate: Sendable {
        fileprivate let view: BoxSceneSnapshot
        fileprivate let binding: SectorBinding
        fileprivate let commit: @MainActor @Sendable () -> Void

        package init<C: Sendable, W: Sendable>(
            view: BoxSceneSnapshot,
            sector: WorldSectorActivation<SceneMeshResourceTable.Handle, C, W>.Snapshot,
            commit: @escaping @MainActor @Sendable (WorldSectorActivation<SceneMeshResourceTable.Handle, C, W>.Snapshot) -> Void
        ) {
            self.view = view
            binding = SectorBinding(handle: sector.generation.render.payload,
                                    manifest: sector.generation.manifest, owner: sector)
            self.commit = { commit(sector) }
        }
    }

    /// Opt-in manual preview for one recooked registered mesh. The native host invokes `stage`
    /// only after the current mesh command retires, validates the complete candidate table, and
    /// adopts one changed handle at the next frame boundary. `maximumLogicalMeshBytesInUse`
    /// bounds the old table plus the candidate mesh during upload; it is a logical estimate,
    /// not a physical Metal or process-memory measurement.
    public struct ManualMeshPreview: Sendable {
        public let maximumLogicalMeshBytesInUse: Int
        let stage: @MainActor @Sendable () throws -> SceneMeshResourceTable

        public init(maximumLogicalMeshBytesInUse: Int,
                    stage: @escaping @MainActor @Sendable () throws -> SceneMeshResourceTable) {
            self.maximumLogicalMeshBytesInUse = maximumLogicalMeshBytesInUse
            self.stage = stage
        }
    }

    package struct MeshStreaming: Sendable {
        package enum Change: Sendable {
            case add(SceneMeshResourceTable.Entry)
            case evict(SceneMeshResourceTable.Handle)
            case optionalDetails(SceneMeshResourceTable, ResourcePressurePolicy.Decision)
        }

        let budgetBytes: Int
        let frameCosts: NativeStreetMeshStream.FrameCosts?
        package let residencyBudget: ResourceResidencyBudget?
        let nextChange: @MainActor @Sendable (Set<SceneMeshResourceTable.Handle>, BoxSceneSnapshot) -> Change?

        package init(budgetBytes: Int, residencyBudget: ResourceResidencyBudget? = nil,
                     frameCosts: NativeStreetMeshStream.FrameCosts? = nil,
                     nextChange: @escaping @MainActor @Sendable (Set<SceneMeshResourceTable.Handle>, BoxSceneSnapshot) -> Change?) {
            self.budgetBytes = budgetBytes
            self.residencyBudget = residencyBudget
            self.frameCosts = frameCosts
            self.nextChange = nextChange
        }
    }

    public struct SkinnedFrame: Sendable {
        public let snapshot: BoxSceneSnapshot
        public let pose: Skeleton.Pose

        public init(snapshot: BoxSceneSnapshot, pose: Skeleton.Pose) {
            self.snapshot = snapshot
            self.pose = pose
        }
    }

    public typealias SkinnedUpdate = @MainActor @Sendable (SkinnedFrame, NativeStreetSceneInput) -> SkinnedFrame?
    public struct StagedSkinnedUpdate: Sendable {
        public let frame: SkinnedFrame
        fileprivate let commit: @MainActor @Sendable () -> Void
        fileprivate let reportsUnchanged: Bool
        public init(frame: SkinnedFrame, commit: @escaping @MainActor @Sendable () -> Void) {
            self.frame = frame
            self.commit = commit
            reportsUnchanged = false
        }

        /// Commit a control-only change with the identical frame. The session
        /// reports `.unchanged` after validating and committing the proposal.
        public static func holding(frame: SkinnedFrame, commit: @escaping @MainActor @Sendable () -> Void) -> Self {
            Self(frame: frame, commit: commit, reportsUnchanged: true)
        }

        private init(frame: SkinnedFrame, commit: @escaping @MainActor @Sendable () -> Void,
                     reportsUnchanged: Bool) {
            self.frame = frame
            self.commit = commit
            self.reportsUnchanged = reportsUnchanged
        }
    }
    public typealias StageSkinnedUpdate = @MainActor @Sendable (SkinnedFrame, NativeStreetSceneInput) -> StagedSkinnedUpdate?

    public let meshTable: SceneMeshResourceTable
    public let snapshot: BoxSceneSnapshot
    fileprivate let update: Update?
    fileprivate var stageUpdate: StageUpdate?
    fileprivate var stageSkinnedUpdate: StageSkinnedUpdate?
    fileprivate var stageSector: (@MainActor @Sendable (NativeStreetSceneInput) -> SectorUpdate?)?
    package let manualMeshPreview: ManualMeshPreview?
    package private(set) var meshStreaming: MeshStreaming?
    package private(set) var temporalReferenceEnabled = false
    private(set) var diagnosticCapture: NativeFrameDiagnosticCaptureSession?
    fileprivate var diagnosticReplay: [NativeStreetSceneInput]?
    fileprivate var acceptsReplayInput: (@MainActor @Sendable (NativeStreetSceneInput) -> Bool)?

    var replayInputCount: Int? { diagnosticReplay?.count }
    var requiresReplayIdentity: Bool { diagnosticReplay != nil }

    /// Fixed input for the opt-in window probe. Ordinary scenes still consume live input.
    package func replayingForWindowProbe(_ inputs: [NativeStreetSceneInput],
                                         capture: NativeFrameDiagnosticCaptureSession? = nil,
                                         acceptsReplayInput: (@MainActor @Sendable (NativeStreetSceneInput) -> Bool)? = nil
    ) throws -> NativeStreetScene {
        // A short probe can observe pose IDs. Full diagnostic capture still
        // requires the rigid route's resource and timing contract.
        guard !inputs.isEmpty, skin == nil || capture == nil else { throw RenderError.resources }
        var copy = self
        copy.diagnosticReplay = inputs
        copy.diagnosticCapture = capture
        copy.acceptsReplayInput = acceptsReplayInput
        return copy
    }

    package func enablingTemporalReference() throws -> NativeStreetScene {
        guard skin == nil, meshStreaming == nil else { throw RenderError.resources }
        var copy = self
        copy.temporalReferenceEnabled = true
        return copy
    }
    let skin: StreetMeshSkin?
    fileprivate let initialPose: Skeleton.Pose?
    fileprivate let skinnedUpdate: SkinnedUpdate?
    private let handles: Set<SceneMeshResourceTable.Handle>

    public init?(meshTable: SceneMeshResourceTable, snapshot: BoxSceneSnapshot,
                 manualMeshPreview: ManualMeshPreview? = nil, update: Update? = nil) {
        let handles = Set(meshTable.entries.map(\.handle))
        let maximumPreviewBytes = 2 * SceneMeshResourceTable.maximumLogicalBytes
        guard Self.valid(snapshot, handles: handles),
              manualMeshPreview.map({
                  $0.maximumLogicalMeshBytesInUse >= meshTable.estimatedLogicalBytes
                      && $0.maximumLogicalMeshBytesInUse <= maximumPreviewBytes
              }) ?? true else { return nil }
        self.meshTable = meshTable
        self.snapshot = snapshot
        self.update = update
        self.manualMeshPreview = manualMeshPreview
        skin = nil
        initialPose = nil
        skinnedUpdate = nil
        self.handles = handles
    }

    /// The stage callback must not publish effects. A nil or rejected proposal
    /// is discarded. This transaction does not cover rendering or persistence.
    public static func staging(meshTable: SceneMeshResourceTable, snapshot: BoxSceneSnapshot,
                               manualMeshPreview: ManualMeshPreview? = nil,
                               update: @escaping StageUpdate) -> Self? {
        guard var scene = Self(meshTable: meshTable, snapshot: snapshot, manualMeshPreview: manualMeshPreview) else { return nil }
        scene.stageUpdate = update
        return scene
    }

    package init?(meshTable: SceneMeshResourceTable, snapshot: BoxSceneSnapshot, meshStreaming: MeshStreaming,
                  update: Update? = nil) {
        guard meshTable.estimatedLogicalBytes <= meshStreaming.budgetBytes else { return nil }
        self.init(meshTable: meshTable, snapshot: snapshot, update: update)
        self.meshStreaming = meshStreaming
    }

    package init?(meshTable: SceneMeshResourceTable, snapshot: BoxSceneSnapshot, sectorStreaming: MeshStreaming,
                  stageSector: @escaping @MainActor @Sendable (NativeStreetSceneInput) -> SectorUpdate?) {
        self.init(meshTable: meshTable, snapshot: snapshot, meshStreaming: sectorStreaming)
        self.stageSector = stageSector
    }

    /// The native host reserves three slots. Configure the skin for that same
    /// count and register its exact source mesh in the scene table.
    public init?(meshTable: SceneMeshResourceTable, initialFrame: SkinnedFrame, skin: StreetMeshSkin,
                 update: SkinnedUpdate? = nil) {
        let handles = Set(meshTable.entries.map(\.handle))
        guard skin.framesInFlight == NativeFrameSubmissions.capacity, skin.budgetBytes > 0,
              meshTable.entries.first(where: { $0.handle == skin.handle })?.mesh == skin.binding.mesh,
              Self.valid(initialFrame.snapshot, handles: handles),
              Self.valid(initialFrame, skin: skin),
              skin.deformation.palette(skin: skin.binding, pose: initialFrame.pose) != nil else { return nil }
        self.meshTable = meshTable
        snapshot = initialFrame.snapshot
        manualMeshPreview = nil
        self.skin = skin
        initialPose = initialFrame.pose
        skinnedUpdate = update
        self.update = nil
        self.handles = handles
    }

    /// As above, with pose and skinning validation before game state commits.
    public static func stagingSkinned(meshTable: SceneMeshResourceTable, initialFrame: SkinnedFrame,
                                      skin: StreetMeshSkin, update: @escaping StageSkinnedUpdate) -> Self? {
        guard var scene = Self(meshTable: meshTable, initialFrame: initialFrame, skin: skin) else { return nil }
        scene.stageSkinnedUpdate = update
        return scene
    }

    fileprivate func supports(_ frame: SkinnedFrame) -> Bool {
        guard let skin else { return false }
        return supports(frame.snapshot) && Self.valid(frame, skin: skin)
            && skin.deformation.palette(skin: skin.binding, pose: frame.pose) != nil
    }

    private static func valid(_ frame: SkinnedFrame, skin: StreetMeshSkin) -> Bool {
        let skeleton = skin.binding.skeleton
        return frame.pose.skeletonID == skeleton.id && frame.pose.locals.count == skeleton.joints.count
            && frame.snapshot.meshPlacements?.contains(where: { $0.resource == skin.handle }) == true
    }

    fileprivate func supports(_ snapshot: BoxSceneSnapshot) -> Bool {
        Self.valid(snapshot, handles: handles)
    }

    fileprivate static func valid(_ snapshot: BoxSceneSnapshot, handles: Set<SceneMeshResourceTable.Handle>) -> Bool {
        snapshot.meshPlacements?.allSatisfy { placement in
            placement.resource.map { handles.contains($0) } ?? false
        } ?? true
    }
}

/// Compares consumed input steps with their nominal clock positions during opt-in capture.
/// Submission counts are distinct from the collector's actual presentation callbacks.
struct NativeReplayDrawDiagnostics {
    private let routeStartHostTime: Double
    private let stepsPerSecond: Int
    let plannedSteps: Int
    private(set) var consumedSteps = 0
    private(set) var measuredDraws = 0
    private(set) var maximumLeadSteps = 0
    private(set) var maximumLagSteps = 0
    private(set) var drawsWithoutTaggedSubmission = 0
    private var ordered = true

    var expectedMeasuredSteps: Int {
        plannedSteps - Int(NativeFrameDiagnosticCollector.measuredWindowStart) * stepsPerSecond
    }

    // Admission uses the submission clock, which can cross a window boundary
    // after the CPU draw started. Equal counts cannot establish equal route IDs.
    func accepts(frameID: UInt64, routeFrameID: UInt64) -> Bool {
        frameID > 0 && frameID <= UInt64(expectedMeasuredSteps)
            && routeFrameID == UInt64(plannedSteps - expectedMeasuredSteps) + frameID
    }

    var submittedSchedule: Bool {
        ordered && consumedSteps == plannedSteps && measuredDraws == expectedMeasuredSteps
            && drawsWithoutTaggedSubmission == 0
    }

    init?(routeStartHostTime: Double, stepsPerSecond: Int, inputCount: Int) {
        guard inputCount == Int(NativeFrameDiagnosticCollector.measuredWindowEnd) * stepsPerSecond else { return nil }
        self.routeStartHostTime = routeStartHostTime
        self.stepsPerSecond = stepsPerSecond
        plannedSteps = inputCount
    }

    mutating func recordDraw(atHostTime now: Double, consumedSteps: Int, submittedTaggedFrame: Bool) {
        self.consumedSteps = consumedSteps
        let elapsed = now - routeStartHostTime
        guard NativeFrameDiagnosticCollector.validRouteTime(elapsed) else { return }
        // The first step is due at route time zero. The endpoint adds no new step.
        let expectedStep = min(plannedSteps, Int(elapsed * Double(stepsPerSecond)) + 1)
        maximumLeadSteps = max(maximumLeadSteps, consumedSteps - expectedStep)
        maximumLagSteps = max(maximumLagSteps, expectedStep - consumedSteps)
        measuredDraws += 1
        // Endpoints alone cannot distinguish skipped inputs from repeated draws.
        if consumedSteps != plannedSteps - expectedMeasuredSteps + measuredDraws { ordered = false }
        if !submittedTaggedFrame { drawsWithoutTaggedSubmission += 1 }
    }
}

/// Runs the same game-owned reducer for native input and headless tests. A rejected
/// update leaves the last accepted snapshot available for rendering.
@MainActor
public final class NativeStreetSceneSession {
    public enum AdvanceResult: Equatable, Sendable {
        case unchanged, updated, rejectedResource, alreadyUpdating
    }

    private let scene: NativeStreetScene
    private var updating = false
    private var nextReplayIndex = 0
    private(set) var replayDrawDiagnostics: NativeReplayDrawDiagnostics?
    public private(set) var snapshot: BoxSceneSnapshot
    public private(set) var pose: Skeleton.Pose?
    package private(set) var activeSector: NativeStreetScene.SectorBinding?

    public init(scene: NativeStreetScene) {
        self.scene = scene
        snapshot = scene.snapshot
        pose = scene.initialPose
        if let replay = scene.diagnosticReplay {
            replayDrawDiagnostics = scene.diagnosticCapture?.makeReplayDrawDiagnostics(inputCount: replay.count)
        }
    }

    func recordReplayDraw(atHostTime now: Double, submittedTaggedFrame: Bool) {
        replayDrawDiagnostics?.recordDraw(atHostTime: now, consumedSteps: nextReplayIndex,
                                          submittedTaggedFrame: submittedTaggedFrame)
    }

    @discardableResult
    public func advance(_ input: NativeStreetSceneInput) -> AdvanceResult {
        advance(input, installedMeshes: nil)
    }

    package func advanceFrame(liveInput: NativeStreetSceneInput, meshStream: NativeStreetMeshStream? = nil)
        -> (frame: NativeStreetFrameInput, result: AdvanceResult) {
        let input: NativeStreetSceneInput
        let step: UInt64?
        if let replay = scene.diagnosticReplay {
            guard nextReplayIndex < replay.count else {
                if let pose { return (.skinned(snapshot, pose), .unchanged) }
                return (.explicit(snapshot), .unchanged)
            }
            input = replay[nextReplayIndex]
            nextReplayIndex += 1
            step = UInt64(nextReplayIndex)
        } else {
            input = liveInput
            step = nil
        }
        let priorPose = step == nil ? nil : pose
        let result = meshStream?.advance(self, input: input) ?? advance(input)
        // A submitted hold can still miss a route objective. Preserve that fact in
        // the ledger even if every subsequent presentation callback arrives.
        if step != nil, let capture = scene.diagnosticCapture, scene.acceptsReplayInput?(input) == false {
            capture.recordSegmentBreak()
        }
        if let pose {
            // An accepted step may still be a hold. Only distinct pose
            // updates can reach the short probe as fresh replay inputs.
            let changed = step != nil && result == .updated && priorPose?.locals != pose.locals
            return (.skinned(snapshot, pose, routeFrameID: changed ? step : nil), result)
        }
        let acceptedStep = result == .updated || result == .unchanged ? step : nil
        return (.explicit(snapshot, routeFrameID: acceptedStep), result)
    }

    func advance(_ input: NativeStreetSceneInput,
                 installedMeshes: Set<SceneMeshResourceTable.Handle>?, admissionFailed: Bool = false) -> AdvanceResult {
        guard !updating else { return .alreadyUpdating }
        updating = true
        defer { updating = false }
        if let stage = scene.stageSector {
            guard !admissionFailed, let installedMeshes else { return .rejectedResource }
            guard let candidate = stage(input) else { return .unchanged }
            let next = candidate.binding
            guard candidate.view.meshPlacements?.contains(where: { $0.resource == next.handle }) == true,
                  NativeStreetScene.valid(candidate.view, handles: installedMeshes) else { return .rejectedResource }
            if let activeSector, activeSector.manifest.sectorID == next.manifest.sectorID {
                // A new generation must have its own installed handle during overlap.
                if activeSector.manifest.generationID == next.manifest.generationID {
                    guard activeSector.manifest == next.manifest, activeSector.handle == next.handle
                    else { return .rejectedResource }
                } else if activeSector.handle == next.handle { return .rejectedResource }
            }
            // No suspension or callback between validation and publication. Keep the previous
            // owner alive through the commit in case its teardown observes the scene.
            withExtendedLifetime(activeSector) {
                snapshot = candidate.view
                activeSector = next
                candidate.commit()
            }
            return .updated
        }
        if let pose, let stage = scene.stageSkinnedUpdate {
            guard let candidate = stage(.init(snapshot: snapshot, pose: pose), input) else { return .unchanged }
            guard scene.supports(candidate.frame) else { return .rejectedResource }
            if candidate.reportsUnchanged {
                guard candidate.frame.snapshot == snapshot, candidate.frame.pose.skeletonID == pose.skeletonID,
                      candidate.frame.pose.locals == pose.locals else { return .rejectedResource }
            }
            snapshot = candidate.frame.snapshot
            self.pose = candidate.frame.pose
            candidate.commit()
            return candidate.reportsUnchanged ? .unchanged : .updated
        }
        if let pose, let update = scene.skinnedUpdate {
            guard let candidate = update(.init(snapshot: snapshot, pose: pose), input) else { return .unchanged }
            guard scene.supports(candidate) else { return .rejectedResource }
            snapshot = candidate.snapshot
            self.pose = candidate.pose
            return .updated
        }
        if let stage = scene.stageUpdate {
            guard let candidate = stage(snapshot, input) else { return .unchanged }
            let supported = installedMeshes.map { NativeStreetScene.valid(candidate.snapshot, handles: $0) }
                ?? scene.supports(candidate.snapshot)
            guard supported else { return .rejectedResource }
            snapshot = candidate.snapshot
            candidate.commit()
            return .updated
        }
        guard let update = scene.update, let candidate = update(snapshot, input) else { return .unchanged }
        let supported = installedMeshes.map { NativeStreetScene.valid(candidate, handles: $0) } ?? scene.supports(candidate)
        guard supported else { return .rejectedResource }
        snapshot = candidate
        return .updated
    }
}

package enum NativeStreetFrameInput {
    case gameplay(SceneSnapshot, pose: Skeleton.Pose? = nil)
    case explicit(BoxSceneSnapshot, routeFrameID: UInt64? = nil)
    case skinned(BoxSceneSnapshot, Skeleton.Pose, routeFrameID: UInt64? = nil)

    var routeFrameID: UInt64? {
        switch self {
        case let .explicit(_, id), let .skinned(_, _, id): return id
        case .gameplay: return nil
        }
    }

    var usesSkin: Bool {
        if case .gameplay(_, .some) = self { return true }
        if case .skinned = self { return true }
        return false
    }
}
