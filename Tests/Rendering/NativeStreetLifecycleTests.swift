import AegisCore
import AegisAssets
import AegisMetal
@testable import AegisPlatform
import AppKit
import Foundation
import Metal
import MetalKit
import XCTest

private final class NativeStreetStartupDelegateSentinel: NSObject, NSApplicationDelegate {}
@MainActor private final class WeakStreetRenderer {
    weak var value: StreetRenderer?
    init(_ value: StreetRenderer) { self.value = value }
}
private actor StreetShutdownGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func pause() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private enum StartupResourceReservationError: Error { case runtimeMissing }

private final class StartupResourceReservation: @unchecked Sendable {
    final class Resource {}

    private let lock = NSLock()
    private var runtime: EngineRuntime?
    private var handles: [EngineResourceHandle<Resource>] = []
    private var stopCallCountStorage = 0

    var stopCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCallCountStorage
    }

    var releasedResourceCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return handles.filter { $0.resource == nil }.count
    }

    func install(runtime: EngineRuntime) {
        lock.lock()
        self.runtime = runtime
        lock.unlock()
    }

    func fillRegistry() throws {
        lock.lock()
        let runtime = self.runtime
        lock.unlock()
        guard let runtime else { throw StartupResourceReservationError.runtimeMissing }

        var reservations: [EngineResourceHandle<Resource>] = []
        for _ in 0..<runtime.configuration.maximumOwnedResources {
            reservations.append(try runtime.retainResource(Resource()))
        }

        lock.lock()
        handles.append(contentsOf: reservations)
        lock.unlock()
    }

    func recordStop() {
        lock.lock()
        stopCallCountStorage += 1
        lock.unlock()
    }
}

private typealias LegacyNativeStreetRun = @MainActor (
    StreetLayout, String, NativeStreetPresentation?, SceneMesh?, ScenePointLight?, URL?,
    NativeStreetFrameRate, CameraOccluders, StreetCameraContinuityOptions?, StreetInstancedMaterials?,
    StreetFrontageMaterial?, StreetDirectionalShadow?, StreetEnvironment?, StreetDiffuseEnvironmentProbe?,
    Bool, NativeStreetColorPath, NativeStreetScene?,
    (@MainActor (CameraContinuity.Diagnostic) -> Void)?, (@MainActor (StreetCameraStatus) -> Void)?
) -> Void

final class NativeStreetLifecycleTests: XCTestCase {
    @MainActor
    func testQuitWaitsForGameCheckpointPublicationWithoutCancellation() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CheckpointStore(directory: directory)
        let reservation = CheckpointWriter.minimumReservation
        let config = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 2,
                                                                 maximumOutstandingMemoryBytes: reservation + 1))
        let jobs = EngineJobSystem(configuration: config)
        let gate = StreetShutdownGate()
        let started = expectation(description: "writer queue blocker started")
        let blocker = try jobs.submit(estimatedMemoryBytes: 1) { started.fulfill(); await gate.pause() }
        await fulfillment(of: [started], timeout: 3)
        let writer = try CheckpointWriter(store: store, jobs: jobs, estimatedMemoryBytes: reservation) { bytes in
            guard bytes.count == 88 else { throw CheckpointStore.Failure.invalid }
        }
        var submissions = 0, captured: Data?, replies = [Bool]()
        var publication: EngineJobHandle<Void>?
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture.publishing(contentID: 42, requested: { _ in true },
            publish: { result in
                guard case let .success(value) = result else { XCTFail("Capture failed"); return nil }
                submissions += 1
                captured = value.data
                publication = try? writer.submit(value.data)
                return publication
            }))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withCheckpointCapture(capture)
        let host = Application(layout: .testStreet, title: "Publication drain", presentation: presentation,
                               decoration: nil, pointLight: nil)
        host.terminationReply = { replies.append($0) }
        _ = try host.startSession(device: device)
        _ = host.lifecycleFrameInput(elapsed: 0, takeInput: { (Controls(), false, [], false) })
        _ = host.lifecycleFrameInput(elapsed: 0, takeInput: { (Controls(), false, [], false) })
        XCTAssertEqual(submissions, 1)
        XCTAssertNil(try XCTUnwrap(publication).outcome)
        host.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        _ = host.lifecycleFrameInput(elapsed: 0, takeInput: { (Controls(), false, [], false) })
        XCTAssertEqual(submissions, 1)
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(replies.isEmpty)
        XCTAssertNil(try XCTUnwrap(publication).outcome)
        await gate.release()
        _ = try await blocker.value()
        let deadline = ContinuousClock.now + .seconds(5)
        while replies.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(try store.load(), try XCTUnwrap(captured))
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateNow)
        await jobs.shutdown()
        XCTAssertEqual(jobs.metrics.reservedMemoryBytes, 0)
    }

    @MainActor
    func testReentrantQuitWaitsForPublicationCallbackToReturnHandle() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let config = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1))
        let jobs = EngineJobSystem(configuration: config)
        var host: Application!, replies = [Bool](), checked = false
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture.publishing(contentID: 42, requested: { _ in true },
            publish: { _ in
                let ticket = try? jobs.submit(estimatedMemoryBytes: 1) { }
                XCTAssertNotNil(ticket)
                XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateLater)
                let end = Date(timeIntervalSinceNow: 0.3)
                while Date() < end {
                    _ = RunLoop.main.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.02))
                }
                XCTAssertTrue(replies.isEmpty)
                checked = true
                return ticket
            }))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withCheckpointCapture(capture)
        host = Application(layout: .testStreet, title: "Reentrant publication", presentation: presentation,
                           decoration: nil, pointLight: nil)
        host.terminationReply = { replies.append($0) }
        defer { host.stopSession(); host = nil }
        _ = try host.startSession(device: device)
        _ = host.lifecycleFrameInput(elapsed: 0, takeInput: { (Controls(), false, [], false) })
        XCTAssertTrue(checked)
        let deadline = ContinuousClock.now + .seconds(5)
        while replies.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(replies, [true])
        await jobs.shutdown()
    }

    @MainActor
    func testFailedCommandInsideCheckpointRequestStopsPublicationAndFutureInput() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        var host: Application!, requested = 0, published = 0
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture.publishing(contentID: 42, requested: { _ in
            requested += 1
            guard let frames = host.lifecycleSubmissions, let ticket = frames.reserve(), frames.submit(ticket) else {
                XCTFail("Missing frame tracker")
                return false
            }
            XCTAssertTrue(frames.failGPUCompletion(ticket))
            return true
        }, publish: { _ in published += 1; return nil }))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withCheckpointCapture(capture)
        host = Application(layout: .testStreet, title: "Failed command", presentation: presentation,
                           decoration: nil, pointLight: nil)
        defer { host.stopSession(); host = nil }
        _ = try host.startSession(device: device)
        _ = host.lifecycleFrameInput(elapsed: 0, takeInput: { (Controls(), false, [], false) })
        XCTAssertEqual(requested, 1)
        XCTAssertNil(host.lifecycleFrameInput(elapsed: 1 / 60) {
            XCTFail("Terminal session consumed more input")
            return (Controls(), false, [], false)
        })
        XCTAssertEqual(requested, 1)
        XCTAssertEqual(published, 0)
    }

    @MainActor
    func testQuitInsideCheckpointRequestDoesNotAdmitPublication() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        var host: Application!, replies = [Bool](), publishes = 0
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture.publishing(contentID: 42, requested: { _ in
            XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateLater)
            return true
        }, publish: { _ in publishes += 1; return nil }))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withCheckpointCapture(capture)
        host = Application(layout: .testStreet, title: "Request quit", presentation: presentation,
                           decoration: nil, pointLight: nil)
        host.terminationReply = { replies.append($0) }
        defer { host.stopSession(); host = nil }
        _ = try host.startSession(device: device)
        _ = host.lifecycleFrameInput(elapsed: 0, takeInput: { (Controls(), false, [], false) })
        XCTAssertEqual(publishes, 0)
        let deadline = ContinuousClock.now + .seconds(5)
        while replies.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(replies, [true])
    }

    @MainActor
    func testFailedCheckpointPublicationAllowsQuitWithoutReportingSuccess() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let config = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1))
        let jobs = EngineJobSystem(configuration: config)
        var ticket: EngineJobHandle<Void>?, replies = [Bool]()
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture.publishing(contentID: 42, requested: { _ in true },
            publish: { _ in
                ticket = try? jobs.submit(estimatedMemoryBytes: 1) { () throws -> Void in
                    throw CheckpointStore.Failure.invalid
                }
                return ticket
            }))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withCheckpointCapture(capture)
        let host = Application(layout: .testStreet, title: "Failed publication", presentation: presentation,
                               decoration: nil, pointLight: nil)
        host.terminationReply = { replies.append($0) }
        _ = try host.startSession(device: device)
        defer { host.stopSession() }
        _ = host.lifecycleFrameInput(elapsed: 0, takeInput: { (Controls(), false, [], false) })
        let job = try XCTUnwrap(ticket)
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        do { try await job.value(); XCTFail("Failure reported as success") } catch CheckpointStore.Failure.invalid {}
        let deadline = ContinuousClock.now + .seconds(5)
        while replies.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(replies, [true])
        await jobs.shutdown()
    }
    @MainActor
    func testRequestedStreetCheckpointMatchesCompletedFrameAndPendingInput() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        XCTAssertNil(NativeStreetCheckpointCapture(contentID: 0, requested: { _ in true }, receive: { _ in }))
        var requested = false, updates = 0, captureUpdates = [Int]()
        var captured = [NativeStreetCheckpointCapture.Value]()
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture(contentID: 42, requested: { _ in requested },
            receive: { result in
                if case let .success(value) = result { captured.append(value); captureUpdates.append(updates) }
                else { XCTFail("Unexpected checkpoint failure") }
            }))
        let presentation = NativeStreetPresentation(update: { _ in updates += 1; return "fixture" }, reset: {})
            .withCheckpointCapture(capture)
        let host = Application(layout: .testStreet, title: "Capture", presentation: presentation,
                               decoration: nil, pointLight: nil)
        _ = try host.startSession(device: device)
        defer { host.stopSession() }
        var expected = StreetSimulation(), tick: UInt64 = 0
        func frame(_ elapsed: Double, _ controls: Controls) throws {
            expected.advance(elapsed: elapsed, controls: controls) { _ in tick += 1 }
            expected.advance(elapsed: 0, controls: Controls())
            let previous = captured.count
            _ = host.lifecycleFrameInput(elapsed: elapsed, takeInput: { (controls, false, [], false) })
            if requested {
                XCTAssertEqual(captured.count, previous + 1)
                let value = try XCTUnwrap(captured.last)
                XCTAssertEqual(value.tick, tick)
                XCTAssertEqual(value.snapshot, expected.snapshot)
                XCTAssertEqual(value.data, try expected.checkpoint(contentID: 42, tick: tick))
                XCTAssertEqual(captureUpdates.last, updates)
            } else { XCTAssertEqual(captured.count, previous) }
        }
        let step = StreetSimulation.fixedStep
        try frame(0, Controls())
        requested = true
        try frame(step / 2, Controls())
        try frame(0, Controls(interact: true)) // Same tick, a new pending edge.
        XCTAssertEqual(captured[0].tick, captured[1].tick)
        XCTAssertNotEqual(captured[0].data, captured[1].data)
        try frame(step / 2, Controls())
        try frame(step * 2.25, Controls(throttle: 1))
        try frame(1, Controls(throttle: 1)) // bounded catch-up, one capture
        var restored = StreetSimulation()
        let value = try XCTUnwrap(captured.last)
        try restored.restoreCheckpoint(value.data, contentID: 42, tick: value.tick)
        XCTAssertEqual(restored.snapshot, expected.snapshot)
        restored.advance(elapsed: step, controls: Controls(throttle: 1))
        expected.advance(elapsed: step, controls: Controls(throttle: 1))
        XCTAssertEqual(restored.snapshot, expected.snapshot)
    }

    @MainActor
    func testCapturedPendingInteractionRestoresExactlyOnce() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let step = StreetSimulation.fixedStep
        var approaching = StreetSimulation()
        for _ in 0..<45 { approaching.advance(elapsed: step, controls: Controls(throttle: 1)) }
        let start = try approaching.checkpoint(contentID: 42, tick: 45)
        let initial = try XCTUnwrap(NativeStreetInitialCheckpoint(data: start, contentID: 42, tick: 45))
        var values = [NativeStreetCheckpointCapture.Value]()
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture(contentID: 42, requested: { _ in true },
            receive: { if case let .success(value) = $0 { values.append(value) } else { XCTFail("Capture failed") } }))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withInitialCheckpoint(initial).withCheckpointCapture(capture)
        let host = Application(layout: .testStreet, title: "Pending input", presentation: presentation,
                               decoration: nil, pointLight: nil)
        _ = try host.startSession(device: device)
        defer { host.stopSession() }
        _ = host.lifecycleFrameInput(elapsed: 0, takeInput: { (Controls(), false, [], false) })
        _ = host.lifecycleFrameInput(elapsed: step / 2, takeInput: { (Controls(interact: true), false, [], false) })
        let pending = try XCTUnwrap(values.last)
        XCTAssertEqual(pending.tick, 45)
        var restored = StreetSimulation()
        try restored.restoreCheckpoint(pending.data, contentID: 42, tick: 45)
        restored.advance(elapsed: step / 2, controls: Controls())
        XCTAssertTrue(restored.snapshot.driving)
        restored.advance(elapsed: step, controls: Controls())
        XCTAssertTrue(restored.snapshot.driving)
    }

    @MainActor
    func testCheckpointRequestRejectsNestedFrameBeforeInput() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        var host: Application!
        var nestedInputReads = 0, nestedWasRejected = false, attempted = false
        var captured: NativeStreetCheckpointCapture.Value?
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture(contentID: 42, requested: { _ in
            guard !attempted else { return false }
            attempted = true
            let nested = host.lifecycleFrameInput(elapsed: StreetSimulation.fixedStep, takeInput: {
                nestedInputReads += 1
                return (Controls(throttle: 1), false, [], false)
            })
            if case nil = nested { nestedWasRejected = true }
            return true
        }, receive: { if case let .success(value) = $0 { captured = value } else { XCTFail("Capture failed") } }))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withCheckpointCapture(capture)
        host = Application(layout: .testStreet, title: "Nested frame", presentation: presentation,
                           decoration: nil, pointLight: nil)
        defer { host.stopSession(); host = nil }
        _ = try host.startSession(device: device)
        _ = host.lifecycleFrameInput(elapsed: StreetSimulation.fixedStep, takeInput: { (Controls(), false, [], false) })
        XCTAssertTrue(nestedWasRejected)
        XCTAssertEqual(nestedInputReads, 0)
        let value = try XCTUnwrap(captured)
        XCTAssertEqual(value.tick, 1)
        var expected = StreetSimulation()
        expected.advance(elapsed: StreetSimulation.fixedStep, controls: Controls())
        expected.advance(elapsed: 0, controls: Controls())
        XCTAssertEqual(value.data, try expected.checkpoint(contentID: 42, tick: 1))
    }

    @MainActor
    func testInvalidStreetCaptureReturnsErrorWithoutStoppingHost() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let base = StreetLayout.testStreet
        let layout = StreetLayout(footprint: base.footprint, buildings: base.buildings,
                                  playerStart: [100, 7], carStart: base.carStart, goal: base.goal)
        var errors = 0
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture(contentID: 42, requested: { _ in true },
            receive: { result in
                if case .failure(.invalidSimulation) = result { errors += 1 }
                else { XCTFail("Expected invalid simulation") }
            }))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withCheckpointCapture(capture)
        let host = Application(layout: layout, title: "Invalid capture", presentation: presentation,
                               decoration: nil, pointLight: nil)
        _ = try host.startSession(device: device)
        defer { host.stopSession() }
        _ = host.lifecycleFrameInput(elapsed: 0, takeInput: { (Controls(), false, [], false) })
        _ = host.lifecycleFrameInput(elapsed: 0, takeInput: { (Controls(), false, [], false) })
        XCTAssertEqual(errors, 2)
        XCTAssertNotNil(host.lifecycleRenderer)
    }

    @MainActor
    func testStreetCaptureRestoredFrameOverflowAndReset() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let bytes = try StreetSimulation().checkpoint(contentID: 42, tick: .max)
        let initial = try XCTUnwrap(NativeStreetInitialCheckpoint(data: bytes, contentID: 42, tick: .max))
        var values = [NativeStreetCheckpointCapture.Value](), overflows = 0, reads = 0
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture(contentID: 42, requested: { _ in true },
            receive: { result in
                switch result {
                case let .success(value): values.append(value)
                case .failure(.tickOverflow): overflows += 1
                case .failure: XCTFail("Unexpected checkpoint failure")
                }
            }))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withInitialCheckpoint(initial).withCheckpointCapture(capture)
        let host = Application(layout: .testStreet, title: "Capture", presentation: presentation,
                               decoration: nil, pointLight: nil)
        _ = try host.startSession(device: device)
        defer { host.stopSession() }
        _ = host.lifecycleFrameInput(elapsed: 1, takeInput: { reads += 1; return (Controls(), false, [], false) })
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(values.last?.tick, .max)
        XCTAssertEqual(values.last?.data, bytes)
        _ = host.lifecycleFrameInput(elapsed: StreetSimulation.fixedStep, takeInput: { (Controls(), false, [], false) })
        XCTAssertEqual(overflows, 1)
        _ = host.lifecycleFrameInput(elapsed: StreetSimulation.fixedStep, takeInput: { (Controls(), true, [], false) })
        XCTAssertEqual(values.last?.tick, 1)
        XCTAssertEqual(overflows, 1)
        let wrong = try XCTUnwrap(NativeStreetCheckpointCapture(contentID: 43, requested: { _ in false }, receive: { _ in }))
        let invalid = Application(layout: .testStreet, title: "Mismatch",
            presentation: presentation.withCheckpointCapture(wrong), decoration: nil, pointLight: nil)
        XCTAssertThrowsError(try invalid.startSession(device: device))
    }

    @MainActor
    func testRestoredStreetEmitsSavedStateBeforeQueuedInputAndResetsFresh() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let step = StreetSimulation.fixedStep
        var expected = StreetSimulation()
        for _ in 0..<45 { expected.advance(elapsed: step, controls: Controls(throttle: 1)) }
        expected.advance(elapsed: step / 2, controls: Controls(interact: true))
        let bytes = try expected.checkpoint(contentID: 42, tick: 45)
        let checkpoint = try XCTUnwrap(NativeStreetInitialCheckpoint(data: bytes, contentID: 42, tick: 45))
        XCTAssertNil(NativeStreetInitialCheckpoint(data: Data(bytes.dropLast()), contentID: 42, tick: 45))
        XCTAssertNil(NativeStreetInitialCheckpoint(data: bytes, contentID: 0, tick: 45))
        let vertices = [SIMD3<Float>(0, 0, 0), [1, 0, 0], [0, 1, 0]].map {
            SceneMesh.Vertex(position: $0, normal: [0, 0, 1])
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 1, 1]))
        let car = SceneMeshResourceTable.Handle(rawValue: 12)
        let person = SceneMeshResourceTable.Handle(rawValue: 7)
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: car, mesh: mesh),
                                                         .init(handle: person, mesh: mesh)]))
        let actors = try XCTUnwrap(table.bindingStreetActors(vehicle: car, pedestrian: person))
        let rest = try XCTUnwrap(Skeleton.Transform())
        let rig = try XCTUnwrap(Skeleton(id: 1, joints: [.init(id: 1, parentIndex: nil, restLocal: rest)],
                                         maximumJoints: 1))
        let influence = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1, 0, 0, 0]))
        let binding = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh,
                                               influences: Array(repeating: influence, count: vertices.count)))
        let skin = StreetMeshSkin(handle: person, binding: binding,
                                  framesInFlight: NativeStreetPresentation.skinFrameCount, budgetBytes: 4096)
        var seen = [SceneSnapshot]()
        var steps = 0, resets = 0, inputReads = 0
        let presentation = NativeStreetPresentation(actorMeshes: actors, pedestrianSkin: skin,
            onStep: { _ in steps += 1 }, pose: { _ in rig.restPose },
            update: { scene in seen.append(scene); return "fixture" }, reset: { resets += 1 })
            .withInitialCheckpoint(checkpoint)
        let host = Application(layout: .testStreet, title: "Checkpoint fixture", presentation: presentation,
                               decoration: nil, pointLight: nil)
        _ = try host.startSession(device: device)
        defer { host.stopSession() }
        func input() -> (Controls, Bool, [CFTimeInterval], Bool) {
            inputReads += 1
            return (Controls(throttle: 1), false, [], false)
        }
        guard case let .gameplay(first, _)? = host.lifecycleFrameInput(elapsed: step, takeInput: input)
        else { return XCTFail("Expected restored street frame") }
        XCTAssertEqual(first, expected.snapshot)
        XCTAssertEqual(inputReads, 0)
        XCTAssertEqual(steps, 0)
        XCTAssertEqual(seen, [expected.snapshot])
        guard case let .gameplay(next, _)? = host.lifecycleFrameInput(elapsed: step / 2, takeInput: input)
        else { return XCTFail("Expected resumed street frame") }
        expected.advance(elapsed: step / 2, controls: Controls(throttle: 1))
        expected.advance(elapsed: 0, controls: Controls())
        XCTAssertEqual(steps, 1)
        XCTAssertTrue(next.driving)
        XCTAssertGreaterThan(next.speed, 0)
        XCTAssertEqual(next, expected.snapshot)
        XCTAssertEqual(inputReads, 1)
        guard case let .gameplay(fresh, _)? = host.lifecycleFrameInput(elapsed: 0, takeInput: {
            (Controls(), true, [], false)
        }) else { return XCTFail("Expected fresh reset") }
        XCTAssertEqual(fresh, StreetSimulation().snapshot)
        XCTAssertEqual(resets, 1)
    }

    @MainActor
    func testInvalidStreetCheckpointFailsStartupAndReleasesRuntime() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let valid = try StreetSimulation().checkpoint(contentID: 42, tick: 45)
        var malformed = valid
        malformed[0] = 0
        var wrongClock = valid
        wrongClock[31] ^= 1
        var invalidFlag = valid
        invalidFlag[84] = 2
        for (data, content, tick) in [(malformed, UInt64(42), UInt64(45)),
                                       (wrongClock, UInt64(42), UInt64(45)),
                                       (invalidFlag, UInt64(42), UInt64(45)),
                                       (valid, UInt64(43), UInt64(45)),
                                       (valid, UInt64(42), UInt64(46))] {
            let checkpoint = try XCTUnwrap(NativeStreetInitialCheckpoint(data: data, contentID: content, tick: tick))
            let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
                .withInitialCheckpoint(checkpoint)
            let host = Application(layout: .testStreet, title: "Invalid checkpoint", presentation: presentation,
                                   decoration: nil, pointLight: nil)
            let runtime = EngineRuntime(configuration: .nativeLab)
            XCTAssertThrowsError(try host.startSession(device: device, runtimeFactory: { runtime })) { error in
                XCTAssertEqual((error as? NativeHostStartupFailure)?.stage, .hostSetup)
            }
            XCTAssertEqual(runtime.state, .stopped)
            XCTAssertEqual(runtime.ownedResourceCount, 0)
            XCTAssertNil(host.lifecycleRenderer)
        }
        let checkpoint = try XCTUnwrap(NativeStreetInitialCheckpoint(data: valid, contentID: 42, tick: 45))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withInitialCheckpoint(checkpoint)
        let recovered = Application(layout: .testStreet, title: "Valid checkpoint", presentation: presentation,
                                    decoration: nil, pointLight: nil)
        _ = try recovered.startSession(device: device)
        XCTAssertNotNil(recovered.lifecycleRenderer)
        recovered.stopSession()
        XCTAssertNil(recovered.lifecycleRenderer)
    }

    @MainActor
    func testStreetCheckpointRejectsExplicitScene() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let bytes = try StreetSimulation().checkpoint(contentID: 42, tick: 0)
        let checkpoint = try XCTUnwrap(NativeStreetInitialCheckpoint(data: bytes, contentID: 42, tick: 0))
        let presentation = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withInitialCheckpoint(checkpoint)
        let box = try XCTUnwrap(BoxSceneSnapshot.Box(center: [0, 0.5, 0], size: [1, 1, 1],
                                                      linearColor: [0.5, 0.5, 0.5]))
        let snapshot = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 0, 0], boxes: [box]))
        let scene = try XCTUnwrap(NativeStreetScene(meshTable: XCTUnwrap(SceneMeshResourceTable([])), snapshot: snapshot))
        let runtime = EngineRuntime(configuration: .nativeLab)
        let host = Application(layout: .testStreet, title: "Incompatible scene", presentation: presentation,
                               decoration: nil, pointLight: nil, explicitScene: scene)
        XCTAssertThrowsError(try host.startSession(device: device, runtimeFactory: { runtime })) { error in
            XCTAssertEqual((error as? NativeHostStartupFailure)?.stage, .rendererCreation)
        }
        XCTAssertEqual(runtime.state, .stopped)
        XCTAssertEqual(runtime.ownedResourceCount, 0)
        let capture = try XCTUnwrap(NativeStreetCheckpointCapture(contentID: 42, requested: { _ in false }, receive: { _ in }))
        let captureOnly = NativeStreetPresentation(update: { _ in "fixture" }, reset: {})
            .withCheckpointCapture(capture)
        let captureRuntime = EngineRuntime(configuration: .nativeLab)
        let captureHost = Application(layout: .testStreet, title: "Incompatible capture", presentation: captureOnly,
                                      decoration: nil, pointLight: nil, explicitScene: scene)
        XCTAssertThrowsError(try captureHost.startSession(device: device, runtimeFactory: { captureRuntime }))
        XCTAssertEqual(captureRuntime.state, .stopped)
        XCTAssertEqual(captureRuntime.ownedResourceCount, 0)
    }

    @MainActor
    func testLegacyFunctionValueSignatureRemainsSourceCompatible() {
        let legacyEntryPoint: LegacyNativeStreetRun = NativeStreetApp.run
        _ = legacyEntryPoint
        _ = NativeStreetApp.runReportingStartupFailure(
            layout:title:presentation:decoration:pointLight:intervalsURL:cadence:cameraOccluders:cameraContinuity:
            instancedMaterials:frontageMaterial:directionalShadow:environment:diffuseProbe:staticFrustumCulling:
            colorPath:explicitScene:cameraDiagnosticCaptured:cameraStatusChanged:device:)
        _ = NativeStreetApp.probeWindow(
            layout:title:decoration:pointLight:intervalsURL:frameRate:cameraOccluders:cameraContinuity:
            instancedMaterials:frontageMaterial:directionalShadow:environment:diffuseProbe:staticFrustumCulling:
            colorPath:explicitScene:cameraDiagnosticCaptured:cameraStatusChanged:)
        _ = StreetRenderer.init(
            device:color:layout:decoration:pointLight:cameraOccluders:cameraContinuity:instancedMaterials:
            frontageMaterial:directionalShadow:environment:diffuseProbe:staticFrustumCulling:
            enableMotionDiagnostics:normalDistributionFiltering:meshTable:skin:)
    }

    @MainActor
    func testPublicEntryPointReturnsTypedRendererFailureAndRestoresEmbeddingApp() throws {
        let app = NSApplication.shared
        let previousDelegate = app.delegate
        let previousActivationPolicy = app.activationPolicy()
        guard app.setActivationPolicy(.accessory) else {
            throw XCTSkip("Could not set the accessory activation policy for the restoration check")
        }
        let sentinel = NativeStreetStartupDelegateSentinel()
        app.delegate = sentinel
        defer {
            app.delegate = previousDelegate
            app.setActivationPolicy(previousActivationPolicy)
        }

        let failure = NativeStreetApp.runReportingStartupFailure(
            layout: .testStreet, title: "Startup failure fixture", device: nil
        )
        XCTAssertEqual(failure?.stage, .rendererCreation)
        XCTAssertTrue(app.delegate === sentinel)
        XCTAssertEqual(app.activationPolicy(), .accessory)
        guard let rendererError = failure?.underlyingError as? RenderError,
              case .unavailable = rendererError else {
            XCTFail("expected an unavailable renderer failure")
            return
        }
    }

    func testNativeHostCanRecoverFromStartupFailureAndReleaseRepeatedSessions() async throws {
        try await MainActor.run {
            let host = Application(layout: .testStreet, title: "Lifecycle fixture", presentation: nil,
                                   decoration: nil, pointLight: nil)
            XCTAssertThrowsError(try host.startSession(device: nil)) { error in
                let failure = error as? NativeHostStartupFailure
                XCTAssertEqual(failure?.stage, .rendererCreation)
                guard let rendererError = failure?.underlyingError as? RenderError,
                      case .unavailable = rendererError else {
                    XCTFail("expected an unavailable renderer failure")
                    return
                }
            }
            host.stopSession()
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let scene = StreetSimulation(layout: .testStreet).snapshot
            var firstPixels: Data?
            for _ in 0..<3 {
                weak var retained: StreetRenderer?
                retained = try host.startSession(device: device)
                XCTAssertNotNil(retained)
                XCTAssertThrowsError(try host.startSession(device: device))
                let pixels = try readStreetPixels(XCTUnwrap(retained), device: device, scene: scene)
                if let firstPixels { XCTAssertEqual(pixels, firstPixels) }
                else { firstPixels = pixels }
                host.stopSession()
                XCTAssertNil(retained)
                host.stopSession()
            }
        }
    }

    @MainActor
    func testQuitDefersAndClosesAdmissionForSubmittedFrame() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let host = Application(layout: .testStreet, title: "Quit drain fixture", presentation: nil,
                               decoration: nil, pointLight: nil)
        host.terminationReply = { _ in }
        _ = try host.startSession(device: device)
        let submissions = try XCTUnwrap(host.lifecycleSubmissions)
        let ticket = try XCTUnwrap(submissions.reserve())
        XCTAssertTrue(submissions.submit(ticket))
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertTrue(submissions.metrics.isClosed)
        XCTAssertNil(submissions.reserve())
        submissions.complete(ticket)
        host.stopSession()
    }

    @MainActor
    func testWindowCloseClosesFrameAndJobAdmission() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let configuration = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 2))
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: configuration)
        let host = Application(layout: .testStreet, title: "Close admission fixture", presentation: nil,
                               decoration: nil, pointLight: nil)
        _ = try host.startSession(device: device, runtimeFactory: { runtime })
        let submissions = try XCTUnwrap(host.lifecycleSubmissions)
        host.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertTrue(submissions.metrics.isClosed)
        XCTAssertNil(submissions.reserve())
        XCTAssertThrowsError(try runtime.submitJob(estimatedMemoryBytes: 1) { 1 })
        host.stopSession()
        XCTAssertEqual(runtime.state, .stopped)
    }

    @MainActor
    func testQuitWaitsForPreviouslyStoppedJobsAndCurrentFrame() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let host = Application(layout: .testStreet, title: "Quit drain fixture", presentation: nil,
                               decoration: nil, pointLight: nil)
        var replies = [Bool]()
        host.terminationReply = { replies.append($0) }
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateNow)
        let configuration = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 2))
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: configuration)
        weak let firstRenderer = try host.startSession(device: device, runtimeFactory: { runtime })
        let gate = StreetShutdownGate()
        let started = expectation(description: "job entered")
        let job = try runtime.submitJob(estimatedMemoryBytes: 1) {
            started.fulfill()
            await gate.pause()
            return 42
        }
        await fulfillment(of: [started], timeout: 3)
        host.stopSession()
        XCTAssertNotNil(firstRenderer)
        weak let secondRenderer = try host.startSession(device: device)
        let submissions = try XCTUnwrap(host.lifecycleSubmissions)
        let ticket = try XCTUnwrap(submissions.reserve())
        XCTAssertTrue(submissions.submit(ticket))
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertTrue(submissions.metrics.isClosed)
        XCTAssertThrowsError(try host.startSession(device: device))
        submissions.complete(ticket)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(replies.isEmpty)
        XCTAssertNotNil(firstRenderer)
        await gate.release()
        _ = try? await job.value()
        let deadline = ContinuousClock.now + .seconds(5)
        while replies.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(replies, [true])
        XCTAssertNil(firstRenderer)
        XCTAssertNil(secondRenderer)
        XCTAssertEqual(runtime.state, .stopped)
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateNow)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(replies, [true])
    }

    @MainActor
    func testQuitDrainsInsideNestedModalRunLoop() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let host = Application(layout: .testStreet, title: "Nested quit fixture", presentation: nil,
                               decoration: nil, pointLight: nil)
        var replies = [Bool]()
        let renderer = WeakStreetRenderer(try host.startSession(device: device))
        let submissions = try XCTUnwrap(host.lifecycleSubmissions)
        let ticket = try XCTUnwrap(submissions.reserve())
        defer { submissions.complete(ticket); host.stopSession() }
        host.terminationReply = {
            XCTAssertEqual(submissions.metrics.retiredCount, 1)
            XCTAssertEqual(submissions.metrics.pendingCount, 0)
            replies.append($0)
        }
        XCTAssertTrue(submissions.submit(ticket))
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        let retire = Timer(timeInterval: 0.2, repeats: false) { _ in
            MainActor.assumeIsolated {
                XCTAssertTrue(replies.isEmpty)
                XCTAssertNotNil(renderer.value)
                XCTAssertEqual(submissions.metrics.pendingCount, 1)
                submissions.complete(ticket)
            }
        }
        RunLoop.main.add(retire, forMode: .modalPanel)
        let deadline = Date(timeIntervalSinceNow: 3)
        withExtendedLifetime(host) {
            while replies.isEmpty && Date() < deadline {
                _ = RunLoop.main.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.05))
            }
        }
        retire.invalidate()
        XCTAssertEqual(replies, [true])
        XCTAssertNil(renderer.value)
    }

    @MainActor
    func testQuitDuringStartupUnwindsBeforeReply() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let host = Application(layout: .testStreet, title: "Startup quit fixture", presentation: nil,
                               decoration: nil, pointLight: nil)
        var replies = [Bool]()
        host.terminationReply = { replies.append($0) }
        let subsystem = EngineSubsystem(identifier: "quit-during-start", start: {
            MainActor.assumeIsolated {
                XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateLater)
            }
        }, stop: {})
        let runtime = try EngineRuntime(configuration: .nativeLab, subsystems: [subsystem])
        XCTAssertThrowsError(try host.startSession(device: device, runtimeFactory: { runtime }))
        XCTAssertEqual(runtime.state, .stopped)
        let deadline = Date(timeIntervalSinceNow: 3)
        while replies.isEmpty && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        XCTAssertEqual(replies, [true])
        XCTAssertNil(host.lifecycleRenderer)
    }

    @MainActor
    func testClosingReplayBeforeQuitKeepsWindowCloseReason() {
        let host = Application(layout: .testStreet, title: "Replay close fixture", presentation: nil,
                               decoration: nil, pointLight: nil)
        var stops = 0
        let replay = NativeReplayCaptureRun { stops += 1 }
        host.replayCaptureRun = replay
        host.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
        guard case .interrupted(.windowClosed)? = replay.result else { return XCTFail("Expected window closure") }
        XCTAssertEqual(stops, 1)
    }

    @MainActor
    func testQuitInterruptsReplayWithoutApprovingTermination() {
        let host = Application(layout: .testStreet, title: "Replay quit fixture", presentation: nil,
                               decoration: nil, pointLight: nil)
        var replies = [Bool]()
        var stops = 0
        host.terminationReply = { replies.append($0) }
        let replay = NativeReplayCaptureRun { stops += 1 }
        host.replayCaptureRun = replay
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
        XCTAssertEqual(host.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
        XCTAssertEqual(stops, 1)
        XCTAssertTrue(replies.isEmpty)
        guard case .interrupted(.quitRequested)? = replay.result else { return XCTFail("Expected interrupted capture") }
    }

    @MainActor
    func testStreetStopRetainsRendererUntilCanceledLoadRetires() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let configuration = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
                                                                        maximumQueuedJobs: 2))
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: configuration)
        let host = Application(layout: .testStreet, title: "Drain fixture", presentation: nil,
                               decoration: nil, pointLight: nil)
        weak let renderer = try host.startSession(device: device, runtimeFactory: { runtime })
        let gate = StreetShutdownGate()
        let started = expectation(description: "loader running")
        let job = try runtime.submitJob(estimatedMemoryBytes: 1) {
            started.fulfill()
            await gate.pause()
            return 42
        }
        await fulfillment(of: [started], timeout: 3)
        host.stopSession()
        XCTAssertEqual(runtime.state, .stopping)
        XCTAssertNotNil(renderer)
        XCTAssertThrowsError(try runtime.submitJob(estimatedMemoryBytes: 1) { 1 })
        // A new session may start while the old job is still retiring.
        weak let replacement = try host.startSession(device: device)
        XCTAssertNotNil(replacement)
        await gate.release()
        _ = try? await job.value()
        let deadline = ContinuousClock.now + .seconds(5)
        while runtime.state != .stopped && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(runtime.state, .stopped)
        XCTAssertNil(renderer)
        XCTAssertNotNil(replacement)
        host.stopSession()
        XCTAssertNil(replacement)
    }

    /// Opt-in visible diagnostic. The extended mode adds 180 seconds of paced rendering.
    @MainActor
    func testVisibleStreetResizeCloseAndRestart() async throws {
        let mode = ProcessInfo.processInfo.environment["AEGIS_TEST_VISIBLE_LIFECYCLE"]
        guard mode == "1" || mode == "180" else {
            throw XCTSkip("Set AEGIS_TEST_VISIBLE_LIFECYCLE=1 or 180 for visible native lifecycle validation.")
        }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let app = NSApplication.shared
        let oldDelegate = app.delegate
        let oldPolicy = app.activationPolicy()
        defer {
            app.delegate = oldDelegate
            _ = app.setActivationPolicy(oldPolicy)
        }
        guard app.setActivationPolicy(.regular) else { throw XCTSkip("Unable to activate an AppKit window") }
        let warmups = 2
        let sustained = mode == "180"
        let measured = sustained ? 12 : 4
        let start = ContinuousClock.now
        var highWaterMetal: UInt64 = 0
        var submitted: UInt64 = 0
        var retired: UInt64 = 0
        var peakPending = 0
        var sampleAfterWarmup: MetalMemorySample?
        var finalSample: MetalMemorySample?

        for index in 0...(warmups + measured) {
            let quitting = index == warmups + measured
            let title = "AEGIS lifecycle diagnostic \(index)"
            let host = Application(layout: .testStreet, title: title, presentation: nil,
                                   decoration: nil, pointLight: nil, startupDevice: device)
            host.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
            XCTAssertNil(host.startupFailure)
            let window = try XCTUnwrap(app.windows.first { $0.title == title && $0.isVisible })
            let view = try XCTUnwrap(window.contentView as? MTKView)
            let tracker = try XCTUnwrap(host.lifecycleSubmissions)
            weak let renderer = host.lifecycleRenderer
            XCTAssertNotNil(renderer)
            view.isPaused = true
            for size in [NSSize(width: 640, height: 400), NSSize(width: 960, height: 600),
                         NSSize(width: 720, height: 480)] {
                window.setContentSize(size)
                view.drawableSize = NSSize(width: size.width * window.backingScaleFactor,
                                           height: size.height * window.backingScaleFactor)
                let before = tracker.metrics.submittedCount
                view.draw()
                let deadline = ContinuousClock.now + .seconds(3)
                while tracker.metrics.submittedCount == before && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                    view.draw()
                }
                XCTAssertGreaterThan(tracker.metrics.submittedCount, before)
                if sustained && index >= warmups && !quitting {
                    let end = ContinuousClock.now + .seconds(5)
                    while ContinuousClock.now < end {
                        try await Task.sleep(for: .milliseconds(33))
                        view.draw()
                    }
                    XCTAssertGreaterThan(tracker.metrics.submittedCount - before, 30)
                }
            }
            // Exercise Quit on the last live window without terminating XCTest.
            var replies: [Bool] = []
            if quitting {
                host.terminationReply = { approved in
                    XCTAssertEqual(tracker.metrics.pendingCount, 0)
                    XCTAssertEqual(tracker.metrics.submittedCount, tracker.metrics.retiredCount)
                    replies.append(approved)
                }
                XCTAssertEqual(host.applicationShouldTerminate(app), .terminateLater)
                XCTAssertEqual(host.applicationShouldTerminate(app), .terminateLater)
                XCTAssertTrue(replies.isEmpty)
                XCTAssertNil(tracker.reserve())
            } else {
                window.close()
                host.stopSession()
            }
            XCTAssertTrue(tracker.metrics.isClosed)
            let deadline = ContinuousClock.now + .seconds(5)
            while (tracker.metrics.pendingCount > 0 || renderer != nil || (quitting && replies.isEmpty))
                && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            if quitting {
                XCTAssertEqual(replies, [true])
                XCTAssertEqual(host.applicationShouldTerminate(app), .terminateNow)
            }
            let result = tracker.metrics
            XCTAssertEqual(result.pendingCount, 0)
            XCTAssertEqual(result.submittedCount, result.retiredCount)
            XCTAssertEqual(result.failedCommitCount, 0)
            XCTAssertNil(renderer)
            XCTAssertFalse(window.isVisible)
            if quitting { continue }
            if index >= warmups {
                submitted += result.submittedCount
                retired += result.retiredCount
                peakPending = max(peakPending, result.peakPendingCount)
            }
            let memory = MetalMemorySample(device: device)
            if index == warmups - 1 { sampleAfterWarmup = memory }
            if index >= warmups {
                highWaterMetal = max(highWaterMetal, UInt64(memory.metalAllocatedBytes))
            }
            if index == warmups + measured - 1 { finalSample = memory }
        }
        XCTAssertEqual(submitted, retired)
        XCTAssertGreaterThanOrEqual(submitted, UInt64(measured * 3))
        let first = try XCTUnwrap(sampleAfterWarmup)
        let last = try XCTUnwrap(finalSample)
        if sustained {
            XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(180))
            XCTAssertLessThanOrEqual(highWaterMetal, UInt64(first.metalAllocatedBytes) + 64 * 1024 * 1024)
            let warmBytes = try XCTUnwrap(first.processPhysicalFootprintBytes)
            let endBytes = try XCTUnwrap(last.processPhysicalFootprintBytes)
            XCTAssertLessThanOrEqual(endBytes, warmBytes + 64 * 1024 * 1024)
        }
        print("Visible street lifecycle duration=\(start.duration(to: .now)) metalClosePeak=\(highWaterMetal) device=\(device.name) warmups=\(warmups) sessions=\(measured) " +
              "submitted=\(submitted) retired=\(retired) peakPending=\(peakPending) liveRenderers=0 " +
              "metalWarm=\(first.metalAllocatedBytes) metalEnd=\(last.metalAllocatedBytes) " +
              "processWarm=\(first.processPhysicalFootprintBytes.map(String.init) ?? "unavailable") " +
              "processEnd=\(last.processPhysicalFootprintBytes.map(String.init) ?? "unavailable")")
    }

    @MainActor
    func testHostRollsBackResourceRegistrationFailureOnceAndCanRetry() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let reservation = StartupResourceReservation()
        let subsystem = EngineSubsystem(identifier: "reservation",
                                        start: { try reservation.fillRegistry() },
                                        stop: { reservation.recordStop() })
        let failingRuntime = try EngineRuntime(configuration: .nativeLab, subsystems: [subsystem])
        reservation.install(runtime: failingRuntime)
        let host = Application(layout: .testStreet, title: "Registration rollback fixture",
                               presentation: nil, decoration: nil, pointLight: nil)

        XCTAssertThrowsError(try host.startSession(device: device, runtimeFactory: { failingRuntime })) { error in
            let failure = error as? NativeHostStartupFailure
            XCTAssertEqual(failure?.stage, .resourceRegistration)
            XCTAssertEqual(failure?.underlyingError as? EngineRuntimeError,
                           .ownedResourceLimitReached(limit: EngineConfiguration.nativeLab.maximumOwnedResources))
        }
        XCTAssertEqual(reservation.stopCallCount, 1)
        XCTAssertEqual(reservation.releasedResourceCount, EngineConfiguration.nativeLab.maximumOwnedResources)
        XCTAssertEqual(failingRuntime.state, .stopped)
        XCTAssertEqual(failingRuntime.ownedResourceCount, 0)

        host.stopSession()
        XCTAssertEqual(reservation.stopCallCount, 1)
        _ = try host.startSession(device: device)
        host.stopSession()
        XCTAssertEqual(reservation.stopCallCount, 1)
    }
}
