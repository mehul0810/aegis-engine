import AegisCore
import AegisMetal
import Foundation
import Metal

private func sectorMesh(floor: SIMD3<Float>, marker: SIMD3<Float>) throws -> SceneMesh {
    let positions: [SIMD3<Float>] = [[0, 0, -3], [0, 0, 3], [8, 0, 3], [8, 0, -3],
                                     [1.65, 0, 0], [2.35, 0, 0], [2.35, 1.4, 0], [1.65, 1.4, 0]]
    let vertices = positions.enumerated().map { index, position in
        SceneMesh.Vertex(position: position, normal: index < 4 ? [0, 1, 0] : [0, 0, 1])
    }
    let floorID = SceneMesh.MaterialHandle(rawValue: 0)
    let markerID = SceneMesh.MaterialHandle(rawValue: 1)
    guard let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.85),
          let floorMaterial = SceneMesh.Material(handle: floorID, linearColor: floor, metallicRoughness: factors),
          let markerMaterial = SceneMesh.Material(handle: markerID, linearColor: marker, metallicRoughness: factors),
          let floorRange = SceneMesh.Submesh(indexRange: 0..<6, material: floorID),
          let markerRange = SceneMesh.Submesh(indexRange: 6..<12, material: markerID),
          let mesh = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7],
                               materials: [floorMaterial, markerMaterial], submeshes: [floorRange, markerRange])
    else { throw WorldCrossingError.invalidFixture }
    return mesh
}

private enum WorldCrossingError: Error {
    case invalidFixture, originDiscontinuity(changedPixels: Int, maxChannelDelta: Int), missingSceneResponse
}

/// Move the simulated camera across one sector boundary and compare the actual same-pose
/// Metal images with the old and new origins and the corresponding resident sets.
func runWorldCrossingReference() throws {
    typealias Window = WorldSectorWindow<Int, SceneMeshResourceTable.Handle>
    let extent = 8.0
    let payloadBytes = MemoryLayout<SceneMeshResourceTable.Handle>.stride
    let size = 256
    guard var window = Window(maximumSectors: 3, maximumSectorBytes: payloadBytes,
                              maximumResidentBytes: 3 * payloadBytes),
          let absoluteStart = WorldPosition(meters: [1e12, 0, 1e12]),
          let device = MTLCreateSystemDefaultDevice(),
          let plan = OffscreenFramePlan(width: size, height: size, maximumBufferBytes: device.maxBufferLength,
                                        budgetBytes: 2 * 1024 * 1024) else { throw WorldCrossingError.invalidFixture }
    // The lab owns a procedural background. Put it behind the camera so only sector-owned
    // geometry and the common sky clear contribute to the comparison.
    let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                              playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])
    let even = SceneMeshResourceTable.Handle(rawValue: 0)
    let odd = SceneMeshResourceTable.Handle(rawValue: 1)
    let evenMesh = try sectorMesh(floor: [0.12, 0.21, 0.19], marker: [0.80, 0.12, 0.03])
    let oddMesh = try sectorMesh(floor: [0.22, 0.18, 0.10], marker: [0.04, 0.14, 0.80])
    guard let table = SceneMeshResourceTable([.init(handle: even, mesh: evenMesh), .init(handle: odd, mesh: oddMesh)]) else {
        throw WorldCrossingError.invalidFixture
    }
    let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: layout, meshTable: table)
    let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)

    func origin(of id: Int) throws -> WorldPosition {
        guard let position = absoluteStart.offset(by: [Double(id) * extent, 0, 0]) else {
            throw WorldCrossingError.invalidFixture
        }
        return position
    }

    func reconcile(_ ids: ClosedRange<Int>) throws -> Int {
        let requests = try ids.map { try Window.Request(id: $0, origin: origin(of: $0), residentBytes: payloadBytes) }
        var added = 0
        try window.reconcile(requests) { request in
            added += 1
            return request.id.isMultiple(of: 2) ? even : odd
        }
        return added
    }

    func render(position: WorldPosition, frameOrigin: WorldPosition, ids: ClosedRange<Int>) throws -> [UInt8] {
        guard let local = position.relative(to: frameOrigin, maximumAxisOffsetMeters: 20) else {
            throw WorldCrossingError.invalidFixture
        }
        var placements: [BoxSceneSnapshot.MeshPlacement] = []
        for id in ids {
            guard let handle = window.payload(for: id),
                  let offset = window.localOrigin(for: id, relativeTo: frameOrigin, maximumAxisOffsetMeters: 20),
                  let placement = BoxSceneSnapshot.MeshPlacement(translation: offset - local, resource: handle) else {
                throw WorldCrossingError.invalidFixture
            }
            placements.append(placement)
        }
        // Normalize the render frame around the player before GPU projection. At a fixed
        // pose, simulation-origin changes must not alter the camera or any shared placement.
        guard let scene = BoxSceneSnapshot(eye: [0, 2, 6], target: [0, 1, 0],
                                          boxes: [], meshPlacements: placements),
              let command = renderer.queue.makeCommandBuffer(),
              renderer.encode(snapshot: scene, aspect: 1, pass: targets.makeScenePass(), command: command) else {
            throw WorldCrossingError.invalidFixture
        }
        try targets.encodeReadback(command)
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw WorldCrossingError.invalidFixture }
        return Array(UnsafeRawBufferPointer(start: targets.readback.contents(), count: plan.readbackBytes))
    }

    func difference(_ a: [UInt8], _ b: [UInt8]) -> (changed: Int, maxChannelDelta: Int) {
        var changed = 0
        var maximum = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            var pixelDelta = 0
            for channel in i..<(i + 4) {
                pixelDelta = max(pixelDelta, abs(Int(a[channel]) - Int(b[channel])))
            }
            if pixelDelta > 0 { changed += 1 }
            maximum = max(maximum, pixelDelta)
        }
        return (changed, maximum)
    }

    let oldOrigin = try origin(of: 1)
    let newOrigin = try origin(of: 2)
    guard let before = newOrigin.offset(by: [-0.25, 0, 0]),
          let crossing = before.offset(by: [0.5, 0, 0]) else { throw WorldCrossingError.invalidFixture }
    let initialLoads = try reconcile(0...2)
    let beforePixels = try render(position: before, frameOrigin: oldOrigin, ids: 0...2)
    let crossingOld = try render(position: crossing, frameOrigin: oldOrigin, ids: 0...2)
    let crossingSameSet = try render(position: crossing, frameOrigin: newOrigin, ids: 0...2)
    let loads = try initialLoads + reconcile(1...3)
    let crossingNew = try render(position: crossing, frameOrigin: newOrigin, ids: 1...3)
    let rebased = difference(crossingOld, crossingNew)
    let originOnly = difference(crossingOld, crossingSameSet)
    let sectorOnly = difference(crossingSameSet, crossingNew)
    let moved = difference(beforePixels, crossingNew)
    guard rebased.changed == 0, originOnly.changed == 0, sectorOnly.changed == 0 else {
        throw WorldCrossingError.originDiscontinuity(changedPixels: rebased.changed, maxChannelDelta: rebased.maxChannelDelta)
    }
    guard moved.changed > 100, moved.maxChannelDelta >= 16, loads == 4, window.residentCount == 3, window.payload(for: 0) == nil else {
        throw WorldCrossingError.missingSceneResponse
    }
    let report = ["width": size, "height": size, "samePoseRebaseChangedPixels": rebased.changed,
                  "samePoseRebaseMaxChannelDelta": rebased.maxChannelDelta,
                  "originOnlyChangedPixels": originOnly.changed, "sectorSetOnlyChangedPixels": sectorOnly.changed,
                  "crossingMotionChangedPixels": moved.changed, "crossingMotionMaxChannelDelta": moved.maxChannelDelta, "residentSectors": window.residentCount,
                  "logicalResidentBytes": window.residentBytes, "sharedLogicalMeshBytes": table.estimatedLogicalBytes,
                  "sectorLoads": loads]
    let json = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
    print(String(decoding: json, as: UTF8.self))
}
