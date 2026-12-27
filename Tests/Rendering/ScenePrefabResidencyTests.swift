import AegisAssets
import AegisCore
import AegisMetal
import CryptoKit
import Foundation
import Metal
import XCTest

/// Use public APIs with one held frame from each hierarchy revision. The
/// authoring CLI test separately checks edits and recovery in decoded pixels.
@MainActor
final class ScenePrefabResidencyTests: XCTestCase {
    func testAnchoredReadersRetainBothGenerationsAndMatchSerialOutput() async throws {
        guard let device = MTLCreateSystemDefaultDevice(), let gate = device.makeSharedEvent() else {
            throw XCTSkip("Metal device and shared event required")
        }
        let cap = 64 << 20
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(.init(
            maximumDecodePeakEstimatedBytes: cap, maximumStagingEstimatedBytes: cap,
            maximumResidentEstimatedBytes: cap, maximumInFlightRetirementEstimatedBytes: cap,
            maximumTotalEstimatedBytes: cap, maximumTotalLogicalBytes: cap, maximumLiveLeaseCount: 24)))
        let heaps = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: cap, sharedBudget: ledger)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Examples/SceneDocumentConsumer")
        let scene = try SceneDocument.decode(Data(contentsOf: folder.appendingPathComponent("scene-v1.json")))
        let view = try XCTUnwrap(scene.views.first)
        let templates = try [template(1, mesh: 9), template(2, mesh: 12)]
        let origin = view.worldOrigin.meters
        func generation(_ x: Double, anchor: UInt32, prior: ScenePrefabHierarchyV1? = nil) throws
            -> ScenePrefabHierarchyV1 {
            let root = try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(WorldPosition(meters: origin + [x,0,-4])),
                                                     orientation: .identity, scale: [1,1,1]))
            let offset = try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(WorldPosition(meters: [1,0,0])),
                                                       orientation: .identity, scale: [1,1,1]))
            return try ScenePrefabHierarchyV1(schemaVersion: 1, sourceRevision: 1, templates: templates,
                placements: [.init(copy: 1, templateID: 2, root: offset,
                                   attachment: .init(parentCopy: 2, parentNode: anchor)),
                             .init(copy: 2, templateID: 1, root: root)],
                maximumInstances: 2, maximumDepth: 2, previous: prior)
        }
        let input = folder.appendingPathComponent("mesh-9.json")
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 2,
                                                             maximumLogicalBytes: 65_536))
        let width = 128, height = 72
        let byteCount = width * height * 4
        var submitted = [SceneSnapshotFrame]()
        func submit(_ hierarchy: ScenePrefabHierarchyV1, tick: UInt64,
                    into buffer: any MTLBuffer, wait: UInt64 = 0) throws -> SceneSnapshotFrame {
            let snapshot = try XCTUnwrap(hierarchy.makeSnapshot(frameIdentifier: tick, views: [view], budget: budget))
            let asset = try StaticMeshPack.readResident(from: input, budget: ledger,
                                                        estimatedDecodePeakBytes: 4 << 20, estimatedResidentBytes: 4096)
            let a = try XCTUnwrap(SceneRenderIdentifier(rawValue: 9))
            let b = try XCTUnwrap(SceneRenderIdentifier(rawValue: 12))
            let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                meshes: [.init(identifier: a, mesh: asset.mesh), .init(identifier: b, mesh: asset.mesh)],
                budget: SceneSnapshotRendererBudget.standard.chargingUploadStaging(), sharedBudget: ledger)
            let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                width: width, height: height, residencyBudget: heaps)
            let frame = try renderer.beginFrame()
            do {
                if wait > 0 { try frame.wait(for: gate, value: wait) }
                let stats = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: view.identifier,
                    renderTargets: targets, pass: targets.makeRenderPassDescriptor(), frame: frame)
                XCTAssertEqual(stats.submittedInstances, 2)
                try frame.withBlitCommandEncoder { blit in
                    blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                        sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                        sourceSize: MTLSize(width: width, height: height, depth: 1),
                        to: buffer, destinationOffset: 0,
                        destinationBytesPerRow: width * 4, destinationBytesPerImage: byteCount)
                }
                try frame.submit()
                submitted.append(frame)
                return frame
            } catch {
                frame.abandon()
                throw error
            }
        }
        func read(_ frame: SceneSnapshotFrame, _ buffer: any MTLBuffer) throws -> SHA256.Digest {
            try frame.waitUntilCompleted()
            guard frame.status == .completed else {
                throw frame.error ?? NSError(domain: "ScenePrefabResidencyTests", code: 1)
            }
            var hash = SHA256()
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer.contents(), count: byteCount))
            return hash.finalize()
        }
        try autoreleasepool {
            let scratch = 2 * byteCount
            let readbacks = try ledger.admit(XCTUnwrap(.init(logicalByteCount: scratch,
                estimatedByteCount: scratch)), to: .staging)
            defer { XCTAssertTrue(ledger.release(readbacks)) }
            let a = try XCTUnwrap(device.makeBuffer(length: byteCount, options: .storageModeShared))
            let b = try XCTUnwrap(device.makeBuffer(length: byteCount, options: .storageModeShared))
            defer {
                // On a thrown assertion or partial submission keep the readback
                // reservation alive until every accepted writer has retired.
                if gate.signaledValue < 2 { gate.signaledValue = 2 }
                for frame in submitted { XCTAssertNoThrow(try frame.waitUntilCompleted()) }
                submitted.removeAll()
            }
            let first = try generation(-1, anchor: 5)
            let old = try submit(first, tick: 1, into: a, wait: 1)
            let firstCharge = ledger.snapshot.currentEstimatedByteCount - scratch
            let firstHeap = heaps.reservedByteCount
            XCTAssertGreaterThan(firstHeap, 0)
            XCTAssertGreaterThan(firstCharge, firstHeap)
            XCTAssertThrowsError(try generation(0, anchor: 6, prior: first)) {
                XCTAssertEqual($0 as? ScenePrefabHierarchyV1.Failure, .unknownAnchor(copy: 1))
            }
            XCTAssertEqual(ledger.snapshot.currentEstimatedByteCount, firstCharge + scratch)
            let second = try generation(0, anchor: 5, prior: first)
            XCTAssertEqual(second.rebuiltCopies, 2)
            XCTAssertNotEqual(first.sha256, second.sha256)
            XCTAssertEqual(first.instances.map(\.identifier), second.instances.map(\.identifier))
            let next = try submit(second, tick: 2, into: b, wait: 2)
            XCTAssertNotEqual(old.status, .completed)
            XCTAssertNotEqual(next.status, .completed)
            XCTAssertEqual(heaps.reservedByteCount, firstHeap * 2)
            XCTAssertEqual(ledger.snapshot.currentEstimatedByteCount, firstCharge * 2 + scratch)
            gate.signaledValue = 1
            let oldPixels = try read(old, a)
            XCTAssertNotEqual(next.status, .completed)
            XCTAssertGreaterThanOrEqual(heaps.reservedByteCount, firstHeap)
            XCTAssertGreaterThanOrEqual(ledger.snapshot.currentEstimatedByteCount, firstCharge + scratch)
            gate.signaledValue = 2
            let newPixels = try read(next, b)
            XCTAssertNotEqual(oldPixels, newPixels)
            // Match each in-flight result to a separate, serial submission.
            XCTAssertEqual(try read(submit(first, tick: 3, into: a), a), oldPixels)
            XCTAssertEqual(try read(submit(second, tick: 4, into: b), b), newPixels)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        guard let end = try await ledger.waitForDrain(timeout: .milliseconds(500)) else {
            return XCTFail("Hierarchy readers retained reservations after the deadline")
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        XCTAssertEqual(heaps.reservedByteCount, 0)
        XCTAssertEqual(end.liveLeaseCount, 0)
        XCTAssertEqual(end.currentLogicalByteCount, 0)
        XCTAssertEqual(end.currentEstimatedByteCount, 0)
        XCTAssertLessThanOrEqual(end.peakEstimatedByteCount, cap)
        XCTAssertLessThanOrEqual(end.peakLiveLeaseCount, 24)
        print("Hierarchy teardown ns=\(elapsed) peakBytes=\(end.peakEstimatedByteCount) "
              + "heapBytes=\(heaps.peakReservedByteCount) peakLeases=\(end.peakLiveLeaseCount) leases=\(end.liveLeaseCount)")
    }

    private func template(_ id: UInt64, mesh: UInt64) throws -> ScenePrefabHierarchyV1.Template {
        let source = """
        {"schemaVersion":1,"views":[{"identifier":1,"camera":{"positionMeters":[0,0,0],"orientationXYZW":[0,0,0,1]},
        "projection":{"verticalFieldOfViewRadians":1,"aspectRatio":1,"nearPlaneMeters":0.1,"farPlaneMeters":1000},
        "worldOriginMeters":[0,0,0],"maximumAxisOffsetMeters":100,"visibilityMask":1}],
        "instances":[{"identifier":5,"entityIdentifier":6,"meshIdentifier":\(mesh),"positionMeters":[0,0,0],
        "orientationXYZW":[0,0,0,1],"scale":[1,1,1],"visibilityMask":1}]}
        """
        let prefab = try ScenePrefabV1(document: SceneDocument.decode(Data(source.utf8)), parents: [:], meshes: [mesh])
        return .init(id: id, revision: 1, prefab: prefab)
    }
}
