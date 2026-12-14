import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import Darwin
import Foundation
import PinnedSceneGame

private struct SceneFile: Decodable {
    enum Asset: String, Decodable {
        case left, right
    }

    struct Resource: Decodable {
        let id: UInt16
        let asset: Asset
    }

    struct Placement: Decodable {
        let id: UInt16
        let translation: [Float]
        let uniformScale: Float
        let headingRadians: Float
    }

    let version: Int
    let eye: [Float]
    let target: [Float]
    let resources: [Resource]
    let placements: [Placement]
}

private struct Inspection: Encodable {
    let schemaVersion: Int
    let registeredMeshes: Int
    let placedMeshes: Int
    let logicalMeshBytes: Int
}

struct SceneError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func fixture(_ name: String, extension ext: String) throws -> URL {
    let resources: Bundle
    if Bundle.main.bundleURL.pathExtension == "app" {
        // Native SwiftPM accessors can look beside Contents instead of inside Resources.
        guard let url = Bundle.main.url(forResource: "PinnedScene_PinnedScene", withExtension: "bundle"),
              let packaged = Bundle(url: url) else { throw SceneError("Missing packaged scene bundle") }
        resources = packaged
    } else {
        resources = .module
    }
    guard let url = resources.url(forResource: name, withExtension: ext, subdirectory: "Fixtures") else {
        throw SceneError("Missing bundled fixture \(name).\(ext)")
    }
    return url
}

private func vector(_ values: [Float], named name: String) throws -> SIMD3<Float> {
    guard values.count == 3, values.allSatisfy(\.isFinite) else {
        throw SceneError("\(name) must contain three finite numbers")
    }
    return SIMD3(values[0], values[1], values[2])
}

private func readBounded(_ handle: FileHandle, limit: Int, name: String) throws -> Data {
    var data = Data()
    while data.count <= limit,
          let chunk = try handle.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
        data.append(chunk)
    }
    guard !data.isEmpty, data.count <= limit else { throw SceneError("\(name) must be 1 to \(limit) bytes") }
    return data
}

private func loadScene() throws -> (SceneMeshResourceTable, BoxSceneSnapshot, Inspection) {
    let handle = try FileHandle(forReadingFrom: fixture("scene", extension: "json"))
    defer { try? handle.close() }
    let data = try readBounded(handle, limit: 8 * 1024, name: "Scene fixture")
    let source = try JSONDecoder().decode(SceneFile.self, from: data)
    guard source.version == 1 else { throw SceneError("Unsupported scene version \(source.version)") }
    guard (1...SceneMeshResourceTable.maximumEntries).contains(source.resources.count),
          source.placements.count <= BoxSceneSnapshot.maximumMeshPlacements else {
        throw SceneError("Scene exceeds the registered mesh or placement limit")
    }
    let entries = try source.resources.map { resource in
        let url = try fixture(resource.asset.rawValue, extension: "mesh.json")
        return SceneMeshResourceTable.Entry(handle: .init(rawValue: resource.id), mesh: try StaticMeshPack.read(from: url))
    }
    guard let table = SceneMeshResourceTable(entries) else {
        throw SceneError("Mesh IDs must be unique and the table must fit the engine upload budget")
    }
    let placements = try source.placements.map { source in
        let translation = try vector(source.translation, named: "placement.translation")
        guard let placement = BoxSceneSnapshot.MeshPlacement(translation: translation,
                                                             uniformScale: source.uniformScale,
                                                             headingRadians: source.headingRadians,
                                                             resource: .init(rawValue: source.id)) else {
            throw SceneError("Placement for mesh \(source.id) is out of range")
        }
        return placement
    }
    let eye = try vector(source.eye, named: "eye")
    let target = try vector(source.target, named: "target")
    guard let snapshot = BoxSceneSnapshot(eye: eye, target: target, boxes: [], meshPlacements: placements) else {
        throw SceneError("Invalid camera or placement list")
    }
    guard NativeStreetScene(meshTable: table, snapshot: snapshot) != nil else {
        throw SceneError("A placement references an unregistered mesh ID")
    }
    return (table, snapshot, Inspection(schemaVersion: source.version, registeredMeshes: entries.count,
                                        placedMeshes: placements.count, logicalMeshBytes: table.estimatedLogicalBytes))
}

// This sample owns its objective and its presentation state.
@MainActor
private final class PanelChallenge {
    typealias State = PanelChallengeState

    private let initial: BoxSceneSnapshot
    private let onStateChange: @MainActor (PanelChallengeState) -> Void
    private(set) var state: State

    init(initial: BoxSceneSnapshot, state: State = State(),
         onStateChange: @escaping @MainActor (PanelChallengeState) -> Void = { _ in }) {
        self.state = state
        self.initial = initial
        self.onStateChange = onStateChange
    }

    private func snapshot(for state: State) -> BoxSceneSnapshot? {
        let shift = SIMD3<Float>(state.offset, 0, 0)
        let color: SIMD3<Float> = state.completed ? [0.05, 0.9, 0.12] : [0.9, 0.48, 0.05]
        guard let marker = BoxSceneSnapshot.Box(center: initial.eye + [PanelChallengeState.markerOffset, -0.7, -4],
                                                size: [0.45, 0.45, 0.45], linearColor: color) else { return nil }
        return BoxSceneSnapshot(eye: initial.eye + shift, target: initial.target + shift,
                                boxes: [marker], meshPlacements: initial.meshPlacements)
    }

    func scene(table: SceneMeshResourceTable) throws -> NativeStreetScene {
        guard let start = snapshot(for: state),
              let scene = NativeStreetScene(meshTable: table, snapshot: start, update: { [self] _, input in
                  let next = state.advancing(elapsedSeconds: input.elapsedSeconds, horizontal: input.horizontal,
                                             action: input.action, reset: input.reset)
                  guard state != next, let candidate = snapshot(for: next) else { return nil }
                  state = next
                  onStateChange(next)
                  return candidate
              }) else { throw SceneError("Could not start the panel challenge") }
        return scene
    }

}

// The consumer persists only its own state. Meshes and snapshots are rebuilt from its scene.
private struct PanelCheckpoint: Codable {
    let version: Int
    let state: PanelChallenge.State

    // Opt-in interchange only. The ordinary reader and writer stay on V1.
    struct Transfer: Codable {
        enum Phase: String, Codable { case pending, complete }
        let version: Int
        let positionMeters: Float
        let objective: Phase
    }

    var transfer: Transfer {
        Transfer(version: 2, positionMeters: state.offset, objective: state.completed ? .complete : .pending)
    }

    @MainActor
    static func read(transfer: Bool = false) throws -> PanelCheckpoint {
        let data = try readBounded(.standardInput, limit: 1024, name: "Panel checkpoint")
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            throw SceneError("Panel checkpoint must be UTF-8 JSON")
        }
        struct Header: Decodable { let version: Int }
        let decoder = JSONDecoder()
        let version = try decoder.decode(Header.self, from: data).version
        guard version == (transfer ? 2 : 1) else { throw SceneError("Unsupported panel checkpoint version \(version)") }
        let checkpoint: Self
        if transfer {
            let migrated = try decoder.decode(Transfer.self, from: data)
            checkpoint = Self(version: 1, state: .init(offset: migrated.positionMeters,
                                                       completed: migrated.objective == .complete))
        } else {
            checkpoint = try decoder.decode(Self.self, from: data)
        }
        let state = checkpoint.state
        guard PanelChallengeState.movementRange.contains(state.offset),
              !state.completed || PanelChallengeState.canActivate(at: state.offset) else {
            throw SceneError("Invalid panel checkpoint state")
        }
        return checkpoint
    }
}

@MainActor
private func approachPanel(_ session: NativeStreetSceneSession) {
    for _ in 0..<40 {
        session.advance(.init(elapsedSeconds: 1.0 / 60, horizontal: 1))
    }
}

private struct ResumeReport: Encodable {
    let restored: PanelChallenge.State
    let restoredCameraOffset: Float
    let afterAction: PanelChallenge.State
    let snapshotChanged: Bool
}

private struct PlayReport: Encodable {
    let earlyAction: PanelChallenge.State
    let reached: PanelChallenge.State
    let completed: PanelChallenge.State
    let reset: PanelChallenge.State
    let completedChangesSnapshot: Bool
    let resetRestoresSnapshot: Bool
    let completionChangesPixels: Bool?
    let resetRestoresPixels: Bool?
    let firstMeshInitialChangedPixels: Int?
    let firstMeshReachedChangedPixels: Int?
    let initialOverlay: PanelChallengeOverlayContent
    let nearbyOverlay: PanelChallengeOverlayContent
    let completedOverlay: PanelChallengeOverlayContent
    let resetOverlay: PanelChallengeOverlayContent
}

@MainActor
private func playCheck(_ game: PanelChallenge, scene: NativeStreetScene, capture: PlayCapture?) throws -> PlayReport {
    let session = NativeStreetSceneSession(scene: scene)
    session.advance(.init(elapsedSeconds: 0, action: true))
    let earlyAction = game.state
    let initialOverlay = game.state.overlayContent
    let initialPixels = try capture?.render(session.snapshot)
    let initialCoverage = try initialPixels.flatMap { try capture?.firstMeshCoverage(session.snapshot, reference: $0) }
    approachPanel(session)
    let reached = game.state
    let nearbyOverlay = game.state.overlayContent
    let reachedSnapshot = session.snapshot
    let reachedPixels = try capture?.render(session.snapshot)
    let reachedCoverage = try reachedPixels.flatMap { try capture?.firstMeshCoverage(session.snapshot, reference: $0) }
    session.advance(.init(elapsedSeconds: 0, action: true))
    let completed = game.state
    let completedOverlay = game.state.overlayContent
    let completedChangesSnapshot = reachedSnapshot != session.snapshot
    let completedPixels = try capture?.render(session.snapshot)
    session.advance(.init(elapsedSeconds: 0, reset: true))
    let resetOverlay = game.state.overlayContent
    let resetPixels = try capture?.render(session.snapshot)
    return PlayReport(earlyAction: earlyAction, reached: reached, completed: completed,
                      reset: game.state, completedChangesSnapshot: completedChangesSnapshot,
                      resetRestoresSnapshot: session.snapshot == scene.snapshot,
                      completionChangesPixels: completedPixels.map { $0 != reachedPixels },
                      resetRestoresPixels: resetPixels.map { $0 == initialPixels },
                      firstMeshInitialChangedPixels: initialCoverage,
                      firstMeshReachedChangedPixels: reachedCoverage,
                      initialOverlay: initialOverlay, nearbyOverlay: nearbyOverlay,
                      completedOverlay: completedOverlay, resetOverlay: resetOverlay)
}

private func printJSON(_ value: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    print(String(decoding: try encoder.encode(value), as: UTF8.self))
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.isEmpty || args == ["--inspect"] || args == ["--play-check"] || args == ["--play-render-check"]
            || args == ["--checkpoint"] || args == ["--resume-check"] || args == ["--window-smoke"]
            || args == ["--export-v2"] || args == ["--restore-v1"]
            || args == ["--overlay-layout-check"] else {
        throw SceneError("Usage: PinnedScene [--inspect|--play-check|--play-render-check|--checkpoint|--resume-check|--export-v2|--restore-v1|--window-smoke|--overlay-layout-check]")
    }
    let (table, snapshot, inspection) = try loadScene()
    let layout = StreetLayout(footprint: Bounds([-30, -40], [30, 25]), buildings: [],
                              playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
    if args == ["--inspect"] {
        try printJSON(inspection)
    } else if args == ["--overlay-layout-check"] {
        try printJSON(objectiveOverlayLayoutCheck())
    } else if args == ["--checkpoint"] {
        let game = PanelChallenge(initial: snapshot)
        let session = NativeStreetSceneSession(scene: try game.scene(table: table))
        approachPanel(session)
        try printJSON(PanelCheckpoint(version: 1, state: game.state))
    } else if args == ["--export-v2"] {
        try printJSON(PanelCheckpoint.read().transfer)
    } else if args == ["--restore-v1"] {
        try printJSON(PanelCheckpoint.read(transfer: true))
    } else if args == ["--resume-check"] {
        let checkpoint = try PanelCheckpoint.read()
        let game = PanelChallenge(initial: snapshot, state: checkpoint.state)
        let session = NativeStreetSceneSession(scene: try game.scene(table: table))
        let restored = game.state
        let before = session.snapshot
        session.advance(.init(elapsedSeconds: 0, action: true))
        try printJSON(ResumeReport(restored: restored, restoredCameraOffset: before.eye.x - snapshot.eye.x,
                                   afterAction: game.state,
                                   snapshotChanged: before != session.snapshot))
    } else if args == ["--play-check"] || args == ["--play-render-check"] {
        let game = PanelChallenge(initial: snapshot)
        let capture = args == ["--play-render-check"] ? try PlayCapture(table: table, layout: layout) : nil
        let report = try playCheck(game, scene: game.scene(table: table), capture: capture)
        if capture != nil, report.completionChangesPixels != true || report.resetRestoresPixels != true {
            throw SceneError("Metal readback mismatch (completion changed: \(report.completionChangesPixels == true), reset restored: \(report.resetRestoresPixels == true))")
        }
        try printJSON(report)
    } else {
        if args == ["--window-smoke"] {
            let scene = try PanelChallenge(initial: snapshot).scene(table: table)
            let count = try NativeStreetApp.probeWindow(layout: layout, title: "Pinned AEGIS Scene", explicitScene: scene)
            print("Pinned scene presented \(count) drawables.")
        } else {
            let overlay = ObjectiveOverlayController(windowTitle: "Pinned AEGIS Scene", initial: PanelChallengeState())
            overlay.start()
            defer { overlay.stop() }
            let game = PanelChallenge(initial: snapshot, onStateChange: overlay.update)
            let scene = try game.scene(table: table)
            NativeStreetApp.run(layout: layout, title: "Pinned AEGIS Scene", explicitScene: scene)
        }
    }
} catch {
    FileHandle.standardError.write(Data("PinnedScene: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
