import AegisAssets
import AegisCore
import Foundation
import XCTest

final class CheckpointWriterTests: XCTestCase, @unchecked Sendable {
    private let bytes = CheckpointWriter.minimumReservation

    private func scheduler(reservation: Int? = nil) throws -> EngineJobSystem {
        EngineJobSystem(configuration: try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 1, maximumOutstandingMemoryBytes: (reservation ?? bytes) + 1)))
    }

    private func fixture(reservation: Int? = nil, _ body: (CheckpointStore, EngineJobSystem) async throws -> Void) async throws {
        let jobs = try scheduler(reservation: reservation)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        do { try await body(CheckpointStore(directory: root), jobs) }
        catch {
            await jobs.shutdown()
            throw error
        }
        await jobs.shutdown()
        XCTAssertEqual(jobs.metrics.reservedMemoryBytes, 0)
    }

    func testBusyCancelledQueuedSaveAndDetachedSlice() async throws {
        try await fixture { store, jobs in
            let (stream, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let blocker = try jobs.submit(estimatedMemoryBytes: 1) { for await _ in stream {} }
            let writer = try CheckpointWriter(store: store, jobs: jobs, estimatedMemoryBytes: bytes) { _ in }
            let first = try writer.submit(Data([1]))
            XCTAssertNil(first.outcome)
            XCTAssertThrowsError(try writer.submit(Data([2]))) {
                guard case CheckpointWriter.Failure.busy = $0 else { return XCTFail("Expected busy") }
            }
            first.cancel()
            do { try await first.value(); XCTFail("Queued save ran") } catch is CancellationError {}
            XCTAssertNil(try store.load())
            var backing = Data(count: bytes)
            backing[bytes - 1] = 9
            let retry = try writer.submit(backing.suffix(CheckpointStore.maximumPayload))
            backing[bytes - 1] = 0
            release.finish()
            try await blocker.value()
            try await retry.value()
            try XCTUnwrap(retry.outcome).get()
            let saved = try XCTUnwrap(store.load())
            XCTAssertEqual(saved.count, CheckpointStore.maximumPayload)
            XCTAssertEqual(saved.last, 9)
        }
    }

    func testRuntimeOwnsPublicationAdmissionAndQueuedCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CheckpointStore(directory: root)
        let estimate = WorldStateGroup.Writer.minimumReservation
        let config = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
            maximumQueuedJobs: 2, maximumOutstandingMemoryBytes: estimate + 1))
        let runtime = try EngineRuntime(configuration: .nativeLab, subsystems: [], jobSystemConfiguration: config)
        let writer = try WorldStateGroup.Writer(store: store, runtime: runtime, estimatedMemoryBytes: estimate)
        let initial = try WorldStateGroup([WorldStatePage(region: 1, tick: 1), WorldStatePage(region: 2, tick: 1)])
        XCTAssertThrowsError(try writer.submit(initial, replacing: nil)) {
            XCTAssertEqual($0 as? EngineRuntimeError, .invalidState(operation: .submitJob, currentState: .created))
        }
        try runtime.start()
        try await writer.submit(initial, replacing: nil).value()
        let (stream, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let blocker = try runtime.submitJob(estimatedMemoryBytes: 1) { for await _ in stream {} }
        let next = try WorldStateGroup([WorldStatePage(region: 1, tick: 2), WorldStatePage(region: 2, tick: 2)])
        let queued = try writer.submit(next, replacing: initial)
        XCTAssertEqual(runtime.jobMetrics?.reservedMemoryBytes, estimate + 1)
        XCTAssertNil(queued.outcome)
        runtime.stopAdmission()
        release.finish()
        do { try await queued.value(); XCTFail("Published after stop") } catch is CancellationError {}
        _ = try? await blocker.value()
        let drained = await runtime.shutdownAndDrain(timeout: 3)
        XCTAssertEqual(drained, .drained)
        XCTAssertTrue(runtime.shutdown().completed)
        XCTAssertEqual(runtime.jobMetrics?.reservedMemoryBytes, 0)
        XCTAssertEqual(try WorldStateGroup.load(from: store), initial)
        XCTAssertThrowsError(try writer.submit(next, replacing: initial)) {
            XCTAssertEqual($0 as? EngineRuntimeError, .invalidState(operation: .submitJob, currentState: .stopped))
        }
    }

    func testCancellationBeforeRenameRollbackAndRetry() async throws {
        try await fixture { store, jobs in
            try store.save(Data([1]), validate: { _ in })
            let writer = try CheckpointWriter(store: store, jobs: jobs, estimatedMemoryBytes: bytes) { payload in
                if payload == Data([2]) { withUnsafeCurrentTask { $0?.cancel() } }
                if payload == Data([3]) { throw CheckpointStore.Failure.invalid }
            }
            XCTAssertThrowsError(try writer.submit(Data()))
            XCTAssertThrowsError(try writer.submit(Data(count: CheckpointStore.maximumPayload + 1)))
            let cancelled = try writer.submit(Data([2]))
            do { try await cancelled.value(); XCTFail("Published") } catch is CancellationError {}
            let invalid = try writer.submit(Data([3]))
            do { try await invalid.value(); XCTFail("Published") } catch CheckpointStore.Failure.invalid {}
            XCTAssertEqual(try store.load(), Data([1]))
            let retry = try writer.submit(Data([4]))
            try await retry.value()
            XCTAssertEqual(try store.load(), Data([4]))
            await jobs.shutdown()
            XCTAssertThrowsError(try writer.submit(Data([5]))) {
                XCTAssertEqual($0 as? EngineJobSystemError, .alreadyShutDown)
            }
        }
    }

    func testCancellationAtOperationReturnPreservesOnlyPublicationSuccess() async throws {
        let jobs = try scheduler()
        let committed = try jobs.submitPublication(estimatedMemoryBytes: 1) {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        try await committed.value()
        let ordinary = try jobs.submit(estimatedMemoryBytes: 1) {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        do { _ = try await ordinary.value(); XCTFail("Lost cancellation") } catch is CancellationError {}
        await jobs.shutdown()
        XCTAssertEqual(jobs.metrics.succeededCount, 1)
        XCTAssertEqual(jobs.metrics.cancelledCount, 1)
    }

    func testRegionalSnapshotIsolatedFromLaterTransferAndStaleRetry() async throws {
        let estimate = WorldStateGroup.Writer.minimumReservation
        try await fixture(reservation: estimate) { store, jobs in
            XCTAssertThrowsError(try WorldStateGroup.Writer(store: store, jobs: jobs, estimatedMemoryBytes: estimate - 1))
            let writer = try WorldStateGroup.Writer(store: store, jobs: jobs, estimatedMemoryBytes: estimate)
            var west = WorldStatePage(region: 1, tick: 4)
            try west.set(entity: 5, cell: 3, value: 7)
            try west.enqueue(id: 1, tick: 5, entity: 5, value: 2)
            let initial = try WorldStateGroup([west, WorldStatePage(region: 2, tick: 4)])
            var moving = initial
            let (stream, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let blocker = try jobs.submit(estimatedMemoryBytes: 1) { for await _ in stream {} }
            let first = try writer.submit(moving, replacing: nil)
            try moving.transfer(entity: 5, from: 1, to: 2, cell: 4, observationSpace: 1)
            XCTAssertThrowsError(try writer.submit(moving, replacing: initial)) {
                guard case CheckpointWriter.Failure.busy = $0 else { return XCTFail("Expected busy") }
            }
            release.finish()
            try await blocker.value()
            try await first.value()
            XCTAssertEqual(try WorldStateGroup.load(from: store), initial)
            let stale = try writer.submit(moving, replacing: nil)
            do { try await stale.value(); XCTFail("Overwrote newer state") } catch WorldStateGroup.Failure.stale {}
            XCTAssertEqual(try WorldStateGroup.load(from: store), initial)
            try await writer.submit(moving, replacing: initial).value()
            XCTAssertEqual(try WorldStateGroup.load(from: store), moving)
        }
    }

    func testRegionalSimulationValidationAndCancellationKeepPreviousGroup() async throws {
        let estimate = WorldStateGroup.Writer.minimumReservation
        try await fixture(reservation: estimate) { store, jobs in
            let writer = try WorldStateGroup.Writer(store: store, jobs: jobs, estimatedMemoryBytes: estimate)
            let pages = [WorldStatePage(region: 1, tick: 4), WorldStatePage(region: 2, tick: 4)]
            let original = try WorldStateGroup(pages)
            let attached = try WorldStateGroup(pages, simulation: Data([4]))
            try await writer.submit(original, replacing: nil).value()
            XCTAssertThrowsError(try writer.submit(attached, replacing: original))
            XCTAssertThrowsError(try writer.submit(original, replacing: original) { _, _ in })
            let invalid = try writer.submit(attached, replacing: original) { _, _ in throw WorldStateGroup.Failure.invalid }
            do { try await invalid.value(); XCTFail("Invalid record saved") } catch WorldStateGroup.Failure.invalid {}
            let cancelled = try writer.submit(attached, replacing: original) { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
            do { try await cancelled.value(); XCTFail("Cancelled record saved") } catch is CancellationError {}
            XCTAssertEqual(try WorldStateGroup.load(from: store), original)
            let validate: @Sendable (Data, WorldStateGroup) throws -> Void = { data, group in
                guard data == Data([4]), group.pages[1]?.tick == 4 else { throw WorldStateGroup.Failure.invalid }
            }
            try await writer.submit(attached, replacing: original, validatingSimulation: validate).value()
            let downgrade = try writer.submit(original, replacing: attached)
            do { try await downgrade.value(); XCTFail("Dropped simulation") } catch WorldStateGroup.Failure.invalid {}
            XCTAssertEqual(try WorldStateGroup.loadSimulation(from: store, validatingSimulation: validate), attached)
        }
    }

    func testGenerationBoundMigrationUsesWriterBudgetAndCancellation() async throws {
        try await fixture { store, jobs in
            try store.save(Data([1, 7]), validate: { _ in })
            let first = try XCTUnwrap(store.loadSnapshot())
            let oldValidator: @Sendable (Data) throws -> Void = { bytes in
                guard bytes.count == 2, bytes.first == 1 else { throw CheckpointStore.Failure.invalid }
            }
            let writer = try CheckpointWriter(store: store, jobs: jobs, estimatedMemoryBytes: bytes) { payload in
                guard payload.count == 3, payload.first == 2 else { throw CheckpointStore.Failure.invalid }
                if payload.last == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let cancelled = try writer.submitReplacement(Data([2, 7, 1]), replacing: first,
                                                         validatePrevious: oldValidator)
            do { try await cancelled.value(); XCTFail("Published cancelled migration") } catch is CancellationError {}
            XCTAssertEqual(try store.loadSnapshot(), first)
            let migrated = try writer.submitReplacement(Data([2, 7, 0]), replacing: first,
                                                        validatePrevious: oldValidator)
            try await migrated.value()
            let current = try XCTUnwrap(store.loadSnapshot())
            XCTAssertEqual(current.generation, 2)
            XCTAssertEqual(current.payload, Data([2, 7, 0]))
            let stale = try writer.submitReplacement(Data([2, 7, 0]), replacing: first,
                                                     validatePrevious: oldValidator)
            do { try await stale.value(); XCTFail("Published a stale migration") }
            catch CheckpointStore.ReplacementFailure.stale {}
            XCTAssertEqual(try store.loadSnapshot(), current)
        }
    }

}
