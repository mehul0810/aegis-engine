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
    case meshReplacementMismatch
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
    let streamed = SceneMeshResourceTable.Handle(rawValue: 2)
    let departing = SceneMeshResourceTable.Handle(rawValue: 3)
    let streamedMesh = try sectorMesh(floor: [0.30, 0.12, 0.26], marker: [0.24, 0.80, 0.10])
    let shared: [SceneMeshResourceTable.Entry] = [.init(handle: even, mesh: evenMesh), .init(handle: odd, mesh: oddMesh)]
    guard let table = SceneMeshResourceTable(shared) else { throw WorldCrossingError.invalidFixture }
    let departingCharge = SceneMeshResourceTable.logicalBytes(for: evenMesh)
    let activeMeshBudget = table.estimatedLogicalBytes + departingCharge
    guard let initialStreamedTable = SceneMeshResourceTable(shared + [.init(handle: departing, mesh: evenMesh)],
                                                            logicalByteBudget: activeMeshBudget) else {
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

    func snapshot(position: WorldPosition, frameOrigin: WorldPosition, ids: ClosedRange<Int>,
                  overriddenHandles: [Int: SceneMeshResourceTable.Handle] = [:]) throws -> BoxSceneSnapshot {
        guard let local = position.relative(to: frameOrigin, maximumAxisOffsetMeters: 20) else {
            throw WorldCrossingError.invalidFixture
        }
        var placements: [BoxSceneSnapshot.MeshPlacement] = []
        for id in ids {
            guard let residentHandle = window.payload(for: id),
                  let offset = window.localOrigin(for: id, relativeTo: frameOrigin, maximumAxisOffsetMeters: 20),
                  let placement = BoxSceneSnapshot.MeshPlacement(translation: offset - local,
                                                                 resource: overriddenHandles[id] ?? residentHandle) else {
                throw WorldCrossingError.invalidFixture
            }
            placements.append(placement)
        }
        // Normalize the render frame around the player before GPU projection. At a fixed
        // pose, simulation-origin changes must not alter the camera or any shared placement.
        guard let scene = BoxSceneSnapshot(eye: [0, 2, 6], target: [0, 1, 0],
                                           boxes: [], meshPlacements: placements) else {
            throw WorldCrossingError.invalidFixture
        }
        return scene
    }

    func pixels(from bindings: StreetOffscreenBindings) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: bindings.readback.contents(), count: plan.readbackBytes))
    }

    func render(_ scene: BoxSceneSnapshot) throws -> [UInt8] {
        guard let command = renderer.queue.makeCommandBuffer(),
              renderer.encode(snapshot: scene, aspect: 1, pass: targets.makeScenePass(), command: command) else {
            throw WorldCrossingError.invalidFixture
        }
        try targets.encodeReadback(command)
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw WorldCrossingError.invalidFixture }
        return pixels(from: targets)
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
    let beforePixels = try render(snapshot(position: before, frameOrigin: oldOrigin, ids: 0...2))
    let crossingOldScene = try snapshot(position: crossing, frameOrigin: oldOrigin, ids: 0...2)
    let crossingOld = try render(crossingOldScene)
    let crossingDeparting = try snapshot(position: crossing, frameOrigin: oldOrigin, ids: 0...2,
                                         overriddenHandles: [0: departing])
    let crossingSameSet = try render(snapshot(position: crossing, frameOrigin: newOrigin, ids: 0...2))
    let loads = try initialLoads + reconcile(1...3)
    let crossingNew = try render(snapshot(position: crossing, frameOrigin: newOrigin, ids: 1...3))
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
    let replacementBudget = activeMeshBudget + SceneMeshResourceTable.logicalBytes(for: streamedMesh)
    let session = try StreetMeshReplacementSession(device: device, layout: layout, table: initialStreamedTable,
                                                    budgetBytes: replacementBudget)
    let replacementTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
    guard let gate = device.makeSharedEvent(), let oldCommand = session.makeCommandBuffer() else {
        throw WorldCrossingError.invalidFixture
    }
    defer { gate.signaledValue = 1 }
    oldCommand.encodeWaitForEvent(gate, value: 1)
    try session.submit(crossingDeparting, to: targets, command: oldCommand)
    try session.evictMesh(departing)
    guard session.logicalBytesInUse() == activeMeshBudget else { throw WorldCrossingError.meshReplacementMismatch }
    try session.addMesh(.init(handle: streamed, mesh: streamedMesh))
    let bytesWhilePending = session.logicalBytesInUse()
    guard bytesWhilePending == replacementBudget, let newCommand = session.makeCommandBuffer(),
          oldCommand.commandQueue === newCommand.commandQueue else {
        throw WorldCrossingError.meshReplacementMismatch
    }
    let crossingStreamed = try snapshot(position: crossing, frameOrigin: newOrigin, ids: 1...3,
                                        overriddenHandles: [3: streamed])
    try session.submit(crossingStreamed, to: replacementTargets, command: newCommand)
    gate.signaledValue = 1
    oldCommand.waitUntilCompleted()
    newCommand.waitUntilCompleted()
    let bytesAfterCompletion = session.logicalBytesInUse()
    guard oldCommand.status == .completed, newCommand.status == .completed,
          bytesAfterCompletion == activeMeshBudget,
          pixels(from: targets) == crossingOld else { throw WorldCrossingError.meshReplacementMismatch }
    let replacementChanged = difference(crossingNew, pixels(from: replacementTargets)).changed
    guard replacementChanged == 0 else { throw WorldCrossingError.meshReplacementMismatch }

    let thirdOrigin = try origin(of: 3)
    guard let thirdPose = thirdOrigin.offset(by: [2, 0, 0]), let thirdCommand = session.makeCommandBuffer() else {
        throw WorldCrossingError.invalidFixture
    }
    let thirdBaseline = try render(snapshot(position: thirdPose, frameOrigin: thirdOrigin, ids: 1...3))
    let thirdStreamed = try snapshot(position: thirdPose, frameOrigin: thirdOrigin, ids: 1...3,
                                     overriddenHandles: [3: streamed])
    try session.submit(thirdStreamed, to: replacementTargets, command: thirdCommand)
    thirdCommand.waitUntilCompleted()
    guard thirdCommand.status == .completed else { throw WorldCrossingError.meshReplacementMismatch }
    let thirdChanged = difference(thirdBaseline, pixels(from: replacementTargets)).changed
    guard thirdChanged > 100 else { throw WorldCrossingError.meshReplacementMismatch }

    // Paired offscreen control. Both paths submit the same visible frame and
    // readback. The second additionally uploads one unused eight-vertex sector
    // mesh before submission. Keeping the upload out of view isolates the CPU
    // upload/admission cost from a content change. This is a microbenchmark,
    // not a display cadence or physical-memory measurement.
    let measuredScene = try snapshot(position: crossing, frameOrigin: newOrigin, ids: 1...3)
    // Release the previous route's third mesh before measuring admission.
    // The fourth charge is reserved for retirement, not a fourth active mesh.
    try session.evictMesh(streamed)
    let probeHandle = streamed
    let warmupPairs = 10, measuredPairs = 60
    var baselineCPU: [Double] = [], uploadCPU: [Double] = [], admissionCPU: [Double] = []
    var baselineGPU: [Double] = [], uploadGPU: [Double] = []
    func elapsedMS(_ start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
    func measure(upload: Bool) throws -> (cpu: Double, admission: Double, gpu: Double) {
        guard let command = session.makeCommandBuffer() else { throw WorldCrossingError.invalidFixture }
        let start = DispatchTime.now().uptimeNanoseconds
        var admission = 0.0
        if upload {
            try session.addMesh(.init(handle: probeHandle, mesh: streamedMesh))
            admission = elapsedMS(start)
            guard session.logicalBytesInUse() == activeMeshBudget else { throw WorldCrossingError.meshReplacementMismatch }
        }
        try session.submit(measuredScene, to: replacementTargets, command: command)
        let cpu = elapsedMS(start)
        command.waitUntilCompleted()
        guard command.status == .completed, command.gpuEndTime >= command.gpuStartTime,
              command.gpuStartTime > 0, pixels(from: replacementTargets) == crossingNew else {
            throw WorldCrossingError.meshReplacementMismatch
        }
        let gpu = (command.gpuEndTime - command.gpuStartTime) * 1000
        if upload { try session.evictMesh(probeHandle) }
        guard session.logicalBytesInUse() == table.estimatedLogicalBytes else { throw WorldCrossingError.meshReplacementMismatch }
        return (cpu, admission, gpu)
    }
    for index in 0..<(warmupPairs + measuredPairs) {
        let control = try measure(upload: false)
        let candidate = try measure(upload: true)
        if index >= warmupPairs {
            baselineCPU.append(control.cpu); baselineGPU.append(control.gpu)
            uploadCPU.append(candidate.cpu); uploadGPU.append(candidate.gpu)
            admissionCPU.append(candidate.admission)
        }
    }
    func p95(_ samples: [Double]) -> Double { samples.sorted()[(samples.count * 95 - 1) / 100] }
    let pairedCPUDelta = zip(uploadCPU, baselineCPU).map { $0.0 - $0.1 }
    let pairedGPUDelta = zip(uploadGPU, baselineGPU).map { $0.0 - $0.1 }
    let uploadReport: [String: Any] = ["warmupPairs": warmupPairs, "measuredPairs": measuredPairs,
        "uploadLogicalBytes": SceneMeshResourceTable.logicalBytes(for: streamedMesh),
        "controlCpuP95Ms": p95(baselineCPU), "uploadFrameCpuP95Ms": p95(uploadCPU),
        "uploadAdmissionCpuP95Ms": p95(admissionCPU), "uploadAdmissionCpuMaxMs": admissionCPU.max()!,
        "controlGpuP95Ms": p95(baselineGPU), "uploadFrameGpuP95Ms": p95(uploadGPU),
        "pairedCpuDeltaP95Ms": p95(pairedCPUDelta), "pairedGpuDeltaP95Ms": p95(pairedGPUDelta),
        "cpuFrameBudgetMs": 16.667, "uploadFrameCpuOverBudget": uploadCPU.filter { $0 > 16.667 }.count]

    let report: [String: Any] = ["uploadMicrobenchmark": uploadReport,
                  "width": size, "height": size, "samePoseRebaseChangedPixels": rebased.changed,
                  "samePoseRebaseMaxChannelDelta": rebased.maxChannelDelta,
                  "originOnlyChangedPixels": originOnly.changed, "sectorSetOnlyChangedPixels": sectorOnly.changed,
                  "crossingMotionChangedPixels": moved.changed, "crossingMotionMaxChannelDelta": moved.maxChannelDelta, "residentSectors": window.residentCount,
                  "logicalResidentBytes": window.residentBytes, "sharedLogicalMeshBytes": table.estimatedLogicalBytes,
                  "sectorLoads": loads, "replacementAtCrossingChangedPixels": replacementChanged,
                  "streamedSectorChangedPixels": thirdChanged, "meshReplacementBytesWhilePending": bytesWhilePending,
                  "meshReplacementBytesAfterCompletion": bytesAfterCompletion]
    let json = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
    print(String(decoding: json, as: UTF8.self))
}
