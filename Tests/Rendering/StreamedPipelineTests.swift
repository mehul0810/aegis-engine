import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

/// Explicit timing opt-in. Each pass starts from the same fixed-step simulation.
final class StreamedPipelineTests: XCTestCase {
    func testFirstAndRepeatedWalkAndHeldSectorReplacement() throws {
        guard ProcessInfo.processInfo.environment["AEGIS_MEASURE_GENERATIONS"] == "1" else {
            throw XCTSkip("Opt-in streamed material performance check")
        }
        guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory else {
            throw XCTSkip("Requires Metal on unified memory")
        }
        typealias Table = SceneMeshResourceTable
        typealias Session = StreetMeshReplacementSession
        let a = Table.Handle(rawValue: 8), b = Table.Handle(rawValue: 9)
        let vertices = [
            SceneMesh.Vertex(position: [-0.7, 1, 0], normal: [0,0,1]),
            SceneMesh.Vertex(position: [0.7, 1, 0], normal: [0,0,1]),
            SceneMesh.Vertex(position: [0, 3, 0], normal: [0,0,1])
        ]
        func mesh(_ rgba: [UInt8]) throws -> SceneMesh {
            let image = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: rgba))
            return try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,2],
                                            linearColor: [1,1,1], baseColor: image))
        }
        let red = try mesh([255,0,0,255]), blue = try mesh([0,0,255,255])
        func entry(_ value: SceneMesh) -> Table.Entry { .init(handle: a, mesh: value) }
        func table(_ value: SceneMesh) throws -> Table {
            try XCTUnwrap(Table([entry(value), .init(handle: b, mesh: red)],
                                shareIdenticalTextures: true, shareMaterialPipelines: true))
        }
        let original = try table(red), changed = try table(blue)
        let unit = Table.logicalBytes(for: red)
        XCTAssertEqual(original.estimatedLogicalBytes, unit * 2)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128,
            maximumBufferBytes: device.maxBufferLength, budgetBytes: 1 << 20))
        let targets = try (0..<2).map { _ in try StreetOffscreenBindings.allocate(plan: plan, device: device) }
        func pixels(_ slot: Int) -> Data {
            Data(bytes: targets[slot].readback.contents(), count: plan.readbackBytes)
        }
        // Two actors per sector interleaved in input order, grouped by the renderer.
        let placements = try [-3, 1, -1, 3].enumerated().map { index, x in
            try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [Float(x), 0, 0],
                resource: x < 0 ? a : b, actorID: .init(rawValue: UInt64(index + 1))))
        }
        func view(_ z: Float, onlyNeighbor: Bool = false) throws -> BoxSceneSnapshot {
            try XCTUnwrap(BoxSceneSnapshot(eye: [0,3,z], target: [0,1.5,-8], boxes: [],
                meshPlacements: onlyNeighbor ? placements.filter { $0.resource == b } : placements))
        }
        func time() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
        let before = device.currentAllocatedSize
        let start = time()
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: .testStreet,
                                          meshTable: original.enablingOffscreenReplacement())
        let session = try Session(renderer: renderer, layout: .testStreet, table: original, budgetBytes: unit * 3)
        let setupMS = time() - start
        let growth = device.currentAllocatedSize - before
        XCTAssertLessThan(setupMS, 2000)
        XCTAssertLessThan(growth, 128 << 20)
        XCTAssertEqual(renderer.meshTextureUploads.uploads, 1)
        let initial = renderer.meshPipelines
        XCTAssertEqual(initial.variants.count, 1)
        XCTAssertEqual(initial.requests, 2)
        XCTAssertEqual(initial.creations, 1)
        XCTAssertFalse(initial.inventoryTruncated)
        print("Stream setup ms \(setupMS) device delta \(growth) variants \(initial.variants)")

        func submit(_ owner: Session, _ scene: BoxSceneSnapshot, slot: Int,
                    gate: (any MTLSharedEvent)? = nil) throws -> any MTLCommandBuffer {
            let command = try XCTUnwrap(owner.makeCommandBuffer())
            if let gate { command.encodeWaitForEvent(gate, value: 1) }
            try owner.submit(scene, to: targets[slot], command: command)
            return command
        }
        func finish(_ command: any MTLCommandBuffer) {
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
        }
        var first = [Data]()
        for lap in 0..<2 {
            var simulation = StreetSimulation(layout: .testStreet)
            var cpu = [Double](), gpu = [Double](), wall = [Double]()
            for tick in 0..<32 {
                let frameStart = time()
                simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1))
                if tick == 16 { try session.replaceMesh(with: entry(blue)) }
                let snapshot = try view(simulation.snapshot.player.position.y + 2)
                let encodeStart = time()
                let command = try submit(session, snapshot, slot: 0)
                cpu.append(time() - encodeStart)
                finish(command)
                wall.append(time() - frameStart)
                gpu.append((command.gpuEndTime - command.gpuStartTime) * 1000)
                if lap == 0 { first.append(pixels(0)) }
                else { XCTAssertTrue(first[tick] == pixels(0), "Replay diverged at tick \(tick)") }
            }
            XCTAssertLessThan(simulation.snapshot.player.position.y, 7)
            XCTAssertNotEqual(first.first, first.last)
            let hitches = wall.filter { $0 > 33.34 }.count
            print("Stream lap \(lap) first ms \(wall[0]) CPU p95/p99 \(cpu.sorted()[30])/\(cpu.max()!) GPU p95 \(gpu.sorted()[30]) wall p95/max \(wall.sorted()[30])/\(wall.max()!) hitches \(hitches)")
            XCTAssertEqual(hitches, 0)
            XCTAssertLessThan(cpu.sorted()[30], 33.34)
            XCTAssertTrue(gpu.allSatisfy { $0 > 0 })
            XCTAssertLessThan(gpu.sorted()[30], 33.34)
            try session.replaceMesh(with: entry(red))
            XCTAssertEqual(session.liveMeshPipelines.requests, 2 + 2 * (lap + 1))
            XCTAssertEqual(session.liveMeshPipelines.creations, initial.creations)
        }

        let still = try view(8), neighbor = try view(8, onlyNeighbor: true)
        finish(try submit(session, neighbor, slot: 0))
        let neighborReference = pixels(0)
        finish(try submit(session, still, slot: 0))
        let oldReference = pixels(0)
        XCTAssertThrowsError(try session.addMesh(entry(red)))
        XCTAssertThrowsError(try session.replace(with: changed))
        finish(try submit(session, still, slot: 0))
        XCTAssertTrue(oldReference == pixels(0))

        func hold(_ owner: Session, whole: Bool) throws -> Data {
            let gate = try XCTUnwrap(device.makeSharedEvent())
            defer { if gate.signaledValue == 0 { gate.signaledValue = 1 } }
            let old = try submit(owner, still, slot: 0, gate: gate)
            let changeStart = time()
            if whole { try owner.replace(with: changed) }
            else { try owner.replaceMesh(with: entry(blue)) }
            let uploadMS = time() - changeStart
            let next = try submit(owner, still, slot: 1)
            XCTAssertNotEqual(old.status, .completed)
            let overlap = owner.logicalBytesInUse()
            XCTAssertEqual(overlap, unit * (whole ? 4 : 3))
            XCTAssertThrowsError(try owner.evictMesh(a))
            gate.signaledValue = 1
            finish(old)
            finish(next)
            XCTAssertTrue(pixels(0) == oldReference)
            let current = pixels(1)
            XCTAssertFalse(current == oldReference)
            XCTAssertEqual(owner.logicalBytesInUse(), unit * 2)
            try owner.evictMesh(a)
            XCTAssertEqual(owner.installedHandles, [b])
            XCTAssertThrowsError(try submit(owner, still, slot: 0))
            finish(try submit(owner, neighbor, slot: 0))
            XCTAssertTrue(neighborReference == pixels(0))
            try owner.evictMesh(b)
            XCTAssertEqual(owner.logicalBytesInUse(), 0)
            print("Stream whole=\(whole) overlap bytes \(overlap) upload ms \(uploadMS) hitch \(uploadMS > 33.34)")
            if !whole { XCTAssertLessThan(uploadMS, 33.34) }
            return current
        }
        let selective = try hold(session, whole: false)
        let whole = try Session(device: device, layout: .testStreet, table: original, budgetBytes: unit * 4)
        let reference = try hold(whole, whole: true)
        XCTAssertTrue(selective == reference)
    }
}
