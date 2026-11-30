import AegisCore
import AegisMetal
import AegisPlatform
import Foundation

/// A synthetic one-lane route. Collision and objective rules belong to this sample.
@MainActor
final class SectorRoute {
    private typealias Window = WorldSectorWindow<Int, SceneMeshResourceTable.Handle>
    private static let tile = SceneMeshResourceTable.Handle(rawValue: 1)
    private static let handleBytes = MemoryLayout<SceneMeshResourceTable.Handle>.stride
    private static let sectorWidth = 8.0
    private static let collisionLimit = 21.5

    static let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                                     playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])

    private let table: SceneMeshResourceTable
    private let origin: WorldPosition
    private var window: Window
    private var distance = 1.0
    private var complete = false

    private struct Checkpoint: Encodable {
        let distanceMeters: Double
        let sector: Int
        let residentSectors: Int
        let complete: Bool
    }

    init() throws {
        let normal: SIMD3<Float> = [0, 1, 0]
        let positions: [SIMD3<Float>] = [[0, 0, -3], [0, 0, 3], [8, 0, 3], [8, 0, -3]]
        let vertices = positions.map { SceneMesh.Vertex(position: $0, normal: normal) }
        guard let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8),
              let floor = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                                    linearColor: [0.15, 0.25, 0.21], metallicRoughness: factors),
              let table = SceneMeshResourceTable([.init(handle: Self.tile, mesh: floor)]),
              let origin = WorldPosition(meters: [1e12, 0, 1e12]),
              let window = Window(maximumSectors: 3, maximumSectorBytes: Self.handleBytes,
                                  maximumResidentBytes: 3 * Self.handleBytes)
        else { throw RenderError.resources }
        self.table = table
        self.origin = origin
        self.window = window
    }

    private var sector: Int { Int(distance / Self.sectorWidth) }

    private var checkpoint: Checkpoint {
        .init(distanceMeters: distance, sector: sector, residentSectors: window.residentCount, complete: complete)
    }

    private func snapshot(distance: Double, complete: Bool) throws -> BoxSceneSnapshot {
        let sector = Int(distance / Self.sectorWidth)
        let active = max(0, sector - 1)...min(2, sector + 1)
        guard let player = origin.offset(by: [distance, 0, 0]),
              let frameOrigin = origin.offset(by: [Double(sector) * Self.sectorWidth, 0, 0]),
              let local = player.relative(to: frameOrigin, maximumAxisOffsetMeters: 8)
        else { throw RenderError.resources }

        let requests = try active.map { id in
            guard let start = origin.offset(by: [Double(id) * Self.sectorWidth, 0, 0]) else {
                throw RenderError.resources
            }
            return Window.Request(id: id, origin: start, residentBytes: Self.handleBytes)
        }
        try window.reconcile(requests) { _ in Self.tile }
        let placements = try active.map { id in
            guard let handle = window.payload(for: id),
                  let offset = window.localOrigin(for: id, relativeTo: frameOrigin, maximumAxisOffsetMeters: 8),
                  let placement = BoxSceneSnapshot.MeshPlacement(translation: offset - local, resource: handle)
            else { throw RenderError.resources }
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

    func scene() throws -> NativeStreetScene {
        let initial = try snapshot(distance: distance, complete: complete)
        guard let scene = NativeStreetScene(meshTable: table, snapshot: initial, update: { [self] _, input in
            var nextDistance = distance
            var nextComplete = complete
            if input.reset {
                nextDistance = 1
                nextComplete = false
            } else {
                nextDistance = min(Self.collisionLimit, max(0.5, distance + Double(input.horizontal) * input.elapsedSeconds * 6))
                if input.action, abs(nextDistance - 18) <= 1 { nextComplete = true }
            }
            guard nextDistance != distance || nextComplete != complete,
                  let candidate = try? snapshot(distance: nextDistance, complete: nextComplete) else { return nil }
            distance = nextDistance
            complete = nextComplete
            return candidate
        }) else { throw RenderError.resources }
        return scene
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
