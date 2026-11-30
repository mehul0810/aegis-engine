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

    public let meshTable: SceneMeshResourceTable
    public let snapshot: BoxSceneSnapshot
    fileprivate let update: Update?
    private let handles: Set<SceneMeshResourceTable.Handle>

    public init?(meshTable: SceneMeshResourceTable, snapshot: BoxSceneSnapshot, update: Update? = nil) {
        let handles = Set(meshTable.entries.map(\.handle))
        guard Self.valid(snapshot, handles: handles) else { return nil }
        self.meshTable = meshTable
        self.snapshot = snapshot
        self.update = update
        self.handles = handles
    }

    fileprivate func supports(_ snapshot: BoxSceneSnapshot) -> Bool {
        Self.valid(snapshot, handles: handles)
    }

    private static func valid(_ snapshot: BoxSceneSnapshot, handles: Set<SceneMeshResourceTable.Handle>) -> Bool {
        snapshot.meshPlacements?.allSatisfy { placement in
            placement.resource.map { handles.contains($0) } ?? false
        } ?? true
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
    public private(set) var snapshot: BoxSceneSnapshot

    public init(scene: NativeStreetScene) {
        self.scene = scene
        snapshot = scene.snapshot
    }

    @discardableResult
    public func advance(_ input: NativeStreetSceneInput) -> AdvanceResult {
        guard !updating else { return .alreadyUpdating }
        guard let update = scene.update else { return .unchanged }
        updating = true
        defer { updating = false }
        guard let candidate = update(snapshot, input) else { return .unchanged }
        guard scene.supports(candidate) else { return .rejectedResource }
        snapshot = candidate
        return .updated
    }
}

enum NativeStreetFrameInput {
    case gameplay(SceneSnapshot)
    case explicit(BoxSceneSnapshot)
}
