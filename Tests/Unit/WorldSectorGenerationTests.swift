import AegisCore
import XCTest

final class WorldSectorGenerationTests: XCTestCase, @unchecked Sendable {
    private struct RenderFixture: Equatable, Sendable {
        let minimumX: Double
        let maximumX: Double
        let boundarySpawnCandidates: [Spawn]
    }

    private struct CollisionFixture: Equatable, Sendable {
        let minimumX: Double
        let maximumX: Double
    }

    private struct WalkabilityFixture: Equatable, Sendable {
        let minimumX: Double
        let maximumX: Double
        let walkable: Bool
    }

    private struct Spawn: Equatable, Sendable {
        let id: UInt64
        let ownerSectorID: UInt64
        let worldX: Double
    }

    private typealias Generation = WorldSectorGeneration<RenderFixture, CollisionFixture, WalkabilityFixture>
    private typealias Stream = WorldSectorStream<UInt64, Generation>
    private static let baseX = 1_000_000_000_000.0
    private static let sectorWidth = 100.0

    private enum FixtureFailure: Error, Equatable {
        case unavailable
    }

    private enum FixtureFactory {
        static func manifest(index: Int, count: Int, generationID: UInt64 = 1,
                             residentBytes: Int = 64) throws -> WorldSectorManifest {
            let sectorID = UInt64(index)
            let origin = try XCTUnwrap(WorldPosition(meters: [
                WorldSectorGenerationTests.baseX + Double(index) * WorldSectorGenerationTests.sectorWidth,
                0, 0
            ]))
            let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: [0, -1, -1],
                                                              maximum: [WorldSectorGenerationTests.sectorWidth, 1, 1]))
            var seams: [WorldSectorSeam] = []
            if index > 0 {
                seams.append(WorldSectorSeam(id: sectorID, neighborSectorID: sectorID - 1))
            }
            if index + 1 < count {
                seams.append(WorldSectorSeam(id: sectorID + 1, neighborSectorID: sectorID + 1))
            }
            return try WorldSectorManifest(sectorID: sectorID, generationID: generationID,
                                           origin: origin, localBounds: bounds,
                                           residentBytes: residentBytes, seams: seams)
        }

        static func generation(index: Int, count: Int, generationID: UInt64 = 1,
                               residentBytes: Int = 64) throws -> Generation {
            let manifest = try manifest(index: index, count: count, generationID: generationID,
                                        residentBytes: residentBytes)
            let minimumX = manifest.origin.meters.x
            let maximumX = minimumX + WorldSectorGenerationTests.sectorWidth
            var boundarySpawnCandidates: [Spawn] = []
            if index > 0 {
                boundarySpawnCandidates.append(Spawn(id: manifest.sectorID,
                                                     ownerSectorID: manifest.sectorID,
                                                     worldX: minimumX))
            }
            if index + 1 < count {
                boundarySpawnCandidates.append(Spawn(id: manifest.sectorID + 1,
                                                     ownerSectorID: manifest.sectorID,
                                                     worldX: maximumX))
            }
            let render = WorldSectorComponent(manifest: manifest,
                                              payload: RenderFixture(minimumX: minimumX,
                                                                     maximumX: maximumX,
                                                                     boundarySpawnCandidates: boundarySpawnCandidates))
            let collision = WorldSectorComponent(manifest: manifest,
                                                 payload: CollisionFixture(minimumX: minimumX,
                                                                           maximumX: maximumX))
            let walkability = WorldSectorComponent(manifest: manifest,
                                                   payload: WalkabilityFixture(minimumX: minimumX,
                                                                               maximumX: maximumX,
                                                                               walkable: true))
            return try Generation(manifest: manifest, render: render, collision: collision,
                                  walkability: walkability)
        }

        static func request(index: Int, count: Int, generationID: UInt64 = 1) throws -> Stream.Request {
            let manifest = try manifest(index: index, count: count, generationID: generationID)
            return .init(id: manifest.sectorID, origin: manifest.origin,
                         residentBytes: manifest.residentBytes, generationID: manifest.generationID)
        }
    }

    private actor RetryLoader {
        private var attempts = 0
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false

        func load(_ request: Stream.Request, started: XCTestExpectation?) async throws -> Generation {
            attempts += 1
            if attempts == 1 { throw FixtureFailure.unavailable }
            if attempts == 2 {
                started?.fulfill()
                if !released { await withCheckedContinuation { continuation = $0 } }
            }
            return try FixtureFactory.generation(index: Int(request.id), count: 5,
                                                 generationID: request.generationID,
                                                 residentBytes: request.residentBytes)
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private actor ReplacementLoader {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false

        func load(_ request: Stream.Request, started: XCTestExpectation) async throws -> Generation {
            if request.generationID == 2 {
                started.fulfill()
                if !released { await withCheckedContinuation { continuation = $0 } }
            }
            return try FixtureFactory.generation(index: Int(request.id), count: 5,
                                                 generationID: request.generationID,
                                                 residentBytes: request.residentBytes)
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private actor ReplacementRecoveryLoader {
        private var replacementAttempts = 0

        func load(_ request: Stream.Request) async throws -> Generation {
            if request.generationID == 2 {
                replacementAttempts += 1
                if replacementAttempts == 1 { throw FixtureFailure.unavailable }
            }
            return try FixtureFactory.generation(index: Int(request.id), count: 5,
                                                 generationID: request.generationID,
                                                 residentBytes: request.residentBytes)
        }

        func attempts() -> Int { replacementAttempts }
    }

    private actor PendingReplacementLoader {
        private var oldContinuation: CheckedContinuation<Void, Never>?
        private var oldReleased = false

        func load(_ request: Stream.Request, oldStarted: XCTestExpectation,
                  newStarted: XCTestExpectation) async throws -> Generation {
            if request.generationID == 1 {
                oldStarted.fulfill()
                if !oldReleased { await withCheckedContinuation { oldContinuation = $0 } }
            } else {
                newStarted.fulfill()
            }
            return try FixtureFactory.generation(index: Int(request.id), count: 5,
                                                 generationID: request.generationID,
                                                 residentBytes: request.residentBytes)
        }

        func releaseOld() {
            oldReleased = true
            oldContinuation?.resume()
            oldContinuation = nil
        }
    }

    func testManifestUsesVersionedGameBoundsAndAbsoluteDoubleCoordinates() throws {
        let generation = try FixtureFactory.generation(index: 4, count: 5)
        let manifest = generation.manifest
        let start = manifest.origin
        let end = try XCTUnwrap(start.offset(by: [Self.sectorWidth, 0, 0]))
        let justOutside = try XCTUnwrap(start.offset(by: [Self.sectorWidth + 0.01, 0, 0]))

        XCTAssertEqual(manifest.version, WorldSectorManifest.currentVersion)
        XCTAssertTrue(manifest.contains(start))
        XCTAssertTrue(manifest.contains(end))
        XCTAssertFalse(manifest.contains(justOutside))
        XCTAssertEqual(manifest.localOrigin(relativeTo: start, maximumAxisOffsetMeters: 1), [0, 0, 0])
        XCTAssertEqual(manifest.origin.meters.x, Self.baseX + 400)

        XCTAssertThrowsError(try WorldSectorManifest(version: WorldSectorManifest.currentVersion + 1,
                                                     sectorID: 9, generationID: 1, origin: start,
                                                     localBounds: manifest.localBounds, residentBytes: 64)) {
            XCTAssertEqual($0 as? WorldSectorManifest.Rejection, .unsupportedVersion)
        }
        let overCallerLimit = [WorldSectorSeam(id: 20, neighborSectorID: 21),
                               WorldSectorSeam(id: 22, neighborSectorID: 23)]
        XCTAssertThrowsError(try WorldSectorManifest(sectorID: 9, generationID: 1, origin: start,
                                                     localBounds: manifest.localBounds, residentBytes: 64,
                                                     seams: overCallerLimit, maximumSeams: 1)) {
            XCTAssertEqual($0 as? WorldSectorManifest.Rejection, .invalidSeams)
        }
        XCTAssertThrowsError(try WorldSectorManifest(sectorID: 9, generationID: 1, origin: start,
                                                     localBounds: manifest.localBounds, residentBytes: 64,
                                                     maximumSeams: WorldSectorManifest.maximumSeamsPerSector + 1)) {
            XCTAssertEqual($0 as? WorldSectorManifest.Rejection, .invalidSeams)
        }
        XCTAssertNil(WorldSectorLocalBounds(minimum: [0, 0, 0], maximum: [0, 1, 1]))
    }

    func testManifestRejectsCollapsedAbsoluteBoundsWithoutCappingWorldExtent() throws {
        let edge = Double(1 << 53)
        let narrow = try XCTUnwrap(WorldSectorLocalBounds(minimum: .zero, maximum: [1, 1, 1]))
        for axis in 0..<3 {
            var meters = SIMD3<Double>.zero
            meters[axis] = edge
            let origin = try XCTUnwrap(WorldPosition(meters: meters))
            XCTAssertThrowsError(try WorldSectorManifest(sectorID: 1, generationID: 1, origin: origin,
                                                         localBounds: narrow, residentBytes: 64)) {
                XCTAssertEqual($0 as? WorldSectorManifest.Rejection, .unrepresentableWorldBounds)
            }

            var maximum = narrow.maximum
            maximum[axis] = 2
            let representable = try XCTUnwrap(WorldSectorLocalBounds(minimum: .zero, maximum: maximum))
            let manifest = try WorldSectorManifest(sectorID: 1, generationID: 1, origin: origin,
                                                   localBounds: representable, residentBytes: 64)
            let upper = try XCTUnwrap(origin.offset(by: maximum))
            XCTAssertTrue(manifest.contains(upper))
        }
    }

    func testGenerationRejectsComponentsFromDifferentSectorRevisions() throws {
        let current = try FixtureFactory.manifest(index: 1, count: 3, generationID: 12)
        let stale = try FixtureFactory.manifest(index: 1, count: 3, generationID: 11)
        let render = WorldSectorComponent(manifest: current,
                                          payload: RenderFixture(minimumX: 0, maximumX: 100,
                                                                 boundarySpawnCandidates: []))
        let collision = WorldSectorComponent(manifest: stale,
                                             payload: CollisionFixture(minimumX: 0, maximumX: 100))
        let walkability = WorldSectorComponent(manifest: current,
                                               payload: WalkabilityFixture(minimumX: 0, maximumX: 100, walkable: true))

        XCTAssertThrowsError(try Generation(manifest: current, render: render, collision: collision,
                                            walkability: walkability)) {
            XCTAssertEqual($0 as? Generation.Rejection, .componentRevisionMismatch)
        }
    }

    func testGenerationRejectsComponentsBuiltFromADifferentManifestWithReusedIDs() throws {
        let current = try FixtureFactory.manifest(index: 1, count: 3, generationID: 12)
        let shiftedOrigin = try XCTUnwrap(current.origin.offset(by: [1, 0, 0]))
        let divergent = try WorldSectorManifest(sectorID: current.sectorID,
                                                generationID: current.generationID,
                                                origin: shiftedOrigin,
                                                localBounds: current.localBounds,
                                                residentBytes: current.residentBytes,
                                                seams: current.seams)
        let render = WorldSectorComponent(manifest: current,
                                          payload: RenderFixture(minimumX: 100, maximumX: 200,
                                                                 boundarySpawnCandidates: []))
        let collision = WorldSectorComponent(manifest: divergent,
                                             payload: CollisionFixture(minimumX: 101, maximumX: 201))
        let walkability = WorldSectorComponent(manifest: current,
                                               payload: WalkabilityFixture(minimumX: 100, maximumX: 200,
                                                                           walkable: true))

        XCTAssertThrowsError(try Generation(manifest: current, render: render, collision: collision,
                                            walkability: walkability)) {
            XCTAssertEqual($0 as? Generation.Rejection, .componentRevisionMismatch)
        }
    }

    func testUnavailableSeamsAndRelocationsKeepAnExplicitVisibleGenerationPolicy() throws {
        let first = try FixtureFactory.manifest(index: 0, count: 5)
        let adjacent = try FixtureFactory.manifest(index: 1, count: 5)
        let destination = try FixtureFactory.manifest(index: 4, count: 5)
        let replacement = try FixtureFactory.manifest(index: 0, count: 5, generationID: 2)

        XCTAssertTrue(first.connects(to: adjacent))
        XCTAssertTrue(adjacent.connects(to: first))
        XCTAssertFalse(first.connects(to: destination))
        XCTAssertEqual(first.transitionDecision(to: destination, intent: .seamCrossing,
                                                destinationReady: true), .invalidSeam)
        XCTAssertEqual(first.transitionDecision(to: adjacent, intent: .seamCrossing,
                                                destinationReady: false), .holdAtSeam)
        XCTAssertEqual(first.transitionDecision(to: adjacent, intent: .seamCrossing,
                                                destinationReady: true), .advanceAcrossSeam)
        XCTAssertEqual(first.transitionDecision(to: adjacent, intent: .teleport,
                                                destinationReady: true), .activateTeleport)
        XCTAssertEqual(first.transitionDecision(to: destination, intent: .teleport,
                                                destinationReady: false), .retainVisibleGeneration)
        XCTAssertEqual(first.transitionDecision(to: destination, intent: .teleport,
                                                destinationReady: true), .activateTeleport)
        XCTAssertEqual(first.transitionDecision(to: first, intent: .reset,
                                                destinationReady: true), .applyReset)
        XCTAssertEqual(first.transitionDecision(to: first, intent: .reset,
                                                destinationReady: false), .retainVisibleGeneration)
        XCTAssertEqual(first.transitionDecision(to: replacement, intent: .generationReplacement,
                                                destinationReady: false), .retainVisibleGeneration)
        XCTAssertEqual(first.transitionDecision(to: replacement, intent: .generationReplacement,
                                                destinationReady: true), .replaceGeneration)
        let otherSectorNewGeneration = try FixtureFactory.manifest(index: 4, count: 5, generationID: 2)
        for ready in [false, true] {
            XCTAssertEqual(first.transitionDecision(to: otherSectorNewGeneration, intent: .generationReplacement,
                                                    destinationReady: ready), .invalidReplacement)
            XCTAssertEqual(first.transitionDecision(to: first, intent: .generationReplacement,
                                                    destinationReady: ready), .invalidReplacement)
        }
    }

    func testSeamBoundsRequireReciprocalTopologyAndPositiveAreaFace() throws {
        let first = try FixtureFactory.manifest(index: 0, count: 5)
        let adjacent = try FixtureFactory.manifest(index: 1, count: 5)
        XCTAssertTrue(first.sharesBoundaryFace(with: adjacent))
        XCTAssertTrue(adjacent.sharesBoundaryFace(with: first))

        func neighbor(_ x: Double, _ y: Double, seamID: UInt64 = 1) throws -> WorldSectorManifest {
            let origin = try XCTUnwrap(WorldPosition(meters: [Self.baseX + x, y, 0]))
            return try WorldSectorManifest(sectorID: 1, generationID: 1, origin: origin,
                localBounds: adjacent.localBounds, residentBytes: 64,
                seams: [WorldSectorSeam(id: seamID, neighborSectorID: 0)])
        }
        let gap = try neighbor(101, 0)
        XCTAssertTrue(first.connects(to: gap))
        XCTAssertFalse(first.sharesBoundaryFace(with: gap))
        XCTAssertFalse(first.sharesBoundaryFace(with: try neighbor(99, 0)))
        XCTAssertFalse(first.sharesBoundaryFace(with: try neighbor(100, 2)))
        XCTAssertFalse(first.sharesBoundaryFace(with: try neighbor(100, 0, seamID: 99)))
        XCTAssertTrue(first.sharesBoundaryFace(with: try neighbor(100, 1)))
    }

    func testForwardAndReversePlaybackKeepsSeamsAndRebasesContinuousAtDifferentWorldSizes() throws {
        for count in [5, 5_000] {
            let forward = try playRoute(count: count, indices: Array(0..<count))
            let reverse = try playRoute(count: count, indices: Array((0..<count).reversed()))
            XCTAssertEqual(Array(reverse.reversed()), forward)
        }

        let reentryIndices = [0, 1, 2, 1, 2, 1, 0]
        let reentry = try playRoute(count: 5, indices: reentryIndices)
        XCTAssertEqual(reentry, reentryIndices.map { Self.baseX + Double($0) * Self.sectorWidth + 0.25 })
    }

    func testMissingAndSlowGenerationNeverExposePartialComponentsAndRetryCommitsTogether() async throws {
        let loader = RetryLoader()
        let started = expectation(description: "retry has started but is still incomplete")
        let stream = try XCTUnwrap(Generation.makeValidatedStream(maximumSectors: 3, maximumSectorBytes: 64,
                                                                   maximumResidentBytes: 192,
                                                                   maximumConcurrentLoads: 1) {
            try await loader.load($0, started: $0.id == 1 ? started : nil)
        })
        let request = try FixtureFactory.request(index: 1, count: 5)

        try await stream.update([request])
        await stream.waitForLoads()
        let failedPayload = await stream.payload(for: request.id)
        let failedError = await stream.loadError(for: request.id)
        XCTAssertNil(failedPayload)
        XCTAssertEqual(failedError as? FixtureFailure, .unavailable)

        try await stream.update([request], retryFailedLoads: true)
        await fulfillment(of: [started], timeout: 3)
        let loadingPayload = await stream.payload(for: request.id)
        let pending = await stream.usage
        XCTAssertNil(loadingPayload)
        XCTAssertEqual(pending.loadingBytes, 64)
        XCTAssertEqual(pending.residentBytes, 0)
        XCTAssertLessThanOrEqual(pending.loadingBytes + pending.residentBytes, 192)

        await loader.release()
        await stream.waitForLoads()
        let committed = await stream.payload(for: request.id)
        let settled = await stream.usage
        let visible = try XCTUnwrap(committed)
        let expectedRevision = WorldSectorComponentRevision(manifest: visible.manifest)
        XCTAssertEqual(visible.render.revision, expectedRevision)
        XCTAssertEqual(visible.collision.revision, expectedRevision)
        XCTAssertEqual(visible.walkability.revision, expectedRevision)
        XCTAssertEqual(settled.residentCount, 1)
        XCTAssertEqual(settled.residentBytes, 64)
        XCTAssertEqual(settled.loadingCount, 0)
        XCTAssertEqual(settled.loadingBytes, 0)
    }

    func testStreamRejectsGenerationReturnedForAnotherSector() async throws {
        let request = try FixtureFactory.request(index: 1, count: 5)
        let stream = try XCTUnwrap(Generation.makeValidatedStream(maximumSectors: 2, maximumSectorBytes: 64,
                                                                   maximumResidentBytes: 128,
                                                                   maximumConcurrentLoads: 1) { _ in
            try FixtureFactory.generation(index: 2, count: 5)
        })

        try await stream.update([request])
        await stream.waitForLoads()
        let payload = await stream.payload(for: request)
        let error = await stream.loadError(for: request)
        let usage = await stream.usage
        XCTAssertNil(payload)
        XCTAssertEqual(error as? Stream.Failure, .payloadDoesNotMatchRequest)
        XCTAssertEqual(usage.residentCount, 0)
        XCTAssertEqual(usage.residentBytes, 0)
        XCTAssertEqual(usage.loadingCount, 0)
        XCTAssertEqual(usage.loadingBytes, 0)
    }

    func testSynchronousWindowCanRejectGenerationReturnedForAnotherRequest() throws {
        typealias Window = WorldSectorWindow<UInt64, Generation>
        let request = try FixtureFactory.request(index: 1, count: 5)
        var window = try XCTUnwrap(Window(maximumSectors: 2, maximumSectorBytes: 64,
                                          maximumResidentBytes: 128))

        XCTAssertThrowsError(try window.reconcile([request], validate: Generation.matches) { _ in
            try FixtureFactory.generation(index: 2, count: 5)
        }) {
            XCTAssertEqual($0 as? Window.Rejection, .payloadDoesNotMatchRequest)
        }
        XCTAssertNil(window.payload(for: request.id, generationID: request.generationID))
        XCTAssertEqual(window.residentCount, 0)
        XCTAssertEqual(window.residentBytes, 0)
    }

    func testReplacementStagesBesideVisibleGenerationAndCommitsWithinOverlapBudget() async throws {
        let loader = ReplacementLoader()
        let started = expectation(description: "replacement generation load started")
        let stream = try XCTUnwrap(Generation.makeValidatedStream(maximumSectors: 2, maximumSectorBytes: 64,
                                                                   maximumResidentBytes: 128,
                                                                   maximumConcurrentLoads: 2) {
            try await loader.load($0, started: started)
        })
        let old = try FixtureFactory.request(index: 1, count: 5, generationID: 1)
        let replacement = try FixtureFactory.request(index: 1, count: 5, generationID: 2)

        try await stream.update([old])
        await stream.waitForLoads()
        let oldBeforeStage = await stream.payload(for: old)
        XCTAssertEqual(oldBeforeStage?.manifest.generationID, 1)

        try await stream.update([old, replacement])
        await fulfillment(of: [started], timeout: 3)
        let oldWhileStaging = await stream.payload(for: old)
        let newWhileStaging = await stream.payload(for: replacement)
        XCTAssertEqual(oldWhileStaging?.manifest.generationID, 1)
        XCTAssertNil(newWhileStaging)
        var usage = await stream.usage
        XCTAssertEqual(usage.residentBytes, 64)
        XCTAssertEqual(usage.loadingBytes, 64)
        XCTAssertLessThanOrEqual(usage.residentBytes + usage.loadingBytes, 128)

        await loader.release()
        await stream.waitForLoads()
        let newBeforeCommit = await stream.payload(for: replacement)
        XCTAssertEqual(newBeforeCommit?.manifest.generationID, 2)

        try await stream.update([replacement])
        let oldAfterCommit = await stream.payload(for: old)
        let newAfterCommit = await stream.payload(for: replacement)
        XCTAssertNil(oldAfterCommit)
        XCTAssertEqual(newAfterCommit?.manifest.generationID, 2)
        usage = await stream.usage
        XCTAssertEqual(usage.residentCount, 1)
        XCTAssertEqual(usage.residentBytes, 64)
        XCTAssertEqual(usage.loadingBytes, 0)
    }

    func testReplacementCannotDiscardVisibleGenerationWhenOverlapBudgetIsInsufficient() async throws {
        let old = try FixtureFactory.request(index: 1, count: 5, generationID: 1)
        let replacement = try FixtureFactory.request(index: 1, count: 5, generationID: 2)
        let stream = try XCTUnwrap(Generation.makeValidatedStream(maximumSectors: 2, maximumSectorBytes: 64,
                                                                   maximumResidentBytes: 64,
                                                                   maximumConcurrentLoads: 1) { request in
            try FixtureFactory.generation(index: Int(request.id), count: 5,
                                          generationID: request.generationID,
                                          residentBytes: request.residentBytes)
        })
        try await stream.update([old])
        await stream.waitForLoads()

        do {
            try await stream.update([old, replacement])
            XCTFail("replacement was accepted without room to retain the visible generation")
        } catch let error as WorldSectorWindow<UInt64, Generation>.Rejection {
            XCTAssertEqual(error, .windowBudgetExceeded)
        }
        let retained = await stream.payload(for: old)
        let missingReplacement = await stream.payload(for: replacement)
        XCTAssertEqual(retained?.manifest.generationID, 1)
        XCTAssertNil(missingReplacement)
        let usage = await stream.usage
        XCTAssertEqual(usage.residentCount, 1)
        XCTAssertEqual(usage.residentBytes, 64)
        XCTAssertEqual(usage.loadingCount, 0)
    }

    func testSectorActivationKeepsOneGenerationAndOriginUntilNextValidTick() async throws {
        let loader = ReplacementRecoveryLoader()
        let stream = try XCTUnwrap(Generation.makeValidatedStream(
            maximumSectors: 2, maximumSectorBytes: 64, maximumResidentBytes: 128, maximumConcurrentLoads: 1
        ) { try await loader.load($0) })
        let old = try FixtureFactory.request(index: 1, count: 5)
        let next = try FixtureFactory.request(index: 1, count: 5, generationID: 2)
        let owner = WorldSectorActivation(stream: stream, sectorID: old.id)
        let shifted = try XCTUnwrap(old.origin.offset(by: [-4, 0, 0]))

        try await stream.update([old])
        await stream.waitForLoads()
        let first = await owner.beginTick(0, requesting: old, relativeTo: old.origin, maximumAxisOffsetMeters: 4)
        let original = try XCTUnwrap(first)
        XCTAssertEqual(original.generation.manifest.generationID, 1)
        XCTAssertEqual(original.localOrigin, .zero)
        try await stream.update([old, next])
        await stream.waitForLoads()
        let failed = await owner.beginTick(1, requesting: next, relativeTo: shifted, maximumAxisOffsetMeters: 4)
        XCTAssertTrue(failed === original)

        try await stream.update([old, next], retryFailedLoads: true)
        await stream.waitForLoads()
        let usage = await stream.usage
        XCTAssertEqual(usage.residentBytes, 128)
        // A qualified lookup uses ID and generation. A stale request must still fail manifest validation.
        let stale = Stream.Request(id: next.id, origin: shifted, residentBytes: 64, generationID: 2)
        let mismatched = await owner.beginTick(2, requesting: stale, relativeTo: shifted, maximumAxisOffsetMeters: 4)
        XCTAssertTrue(mismatched === original)
        let rejected = await owner.beginTick(3, requesting: next, relativeTo: shifted, maximumAxisOffsetMeters: 3)
        XCTAssertTrue(rejected === original)
        let sameTick = await owner.beginTick(3, requesting: next, relativeTo: shifted, maximumAxisOffsetMeters: 4)
        XCTAssertTrue(sameTick === original)

        let retry = await owner.beginTick(4, requesting: next, relativeTo: shifted, maximumAxisOffsetMeters: 4)
        let activated = try XCTUnwrap(retry)
        XCTAssertEqual(activated.frameOrigin, shifted)
        XCTAssertEqual(activated.localOrigin, [4, 0, 0])
        let expected = WorldSectorComponentRevision(manifest: try FixtureFactory.manifest(
            index: 1, count: 5, generationID: 2
        ))
        XCTAssertEqual(activated.generation.render.revision, expected)
        XCTAssertEqual(activated.generation.collision.revision, expected)
        XCTAssertEqual(activated.generation.walkability.revision, expected)
        let late = await owner.beginTick(2, requesting: old, relativeTo: old.origin, maximumAxisOffsetMeters: 4)
        XCTAssertNil(late)
        let frozen = await owner.beginTick(4, requesting: old, relativeTo: old.origin, maximumAxisOffsetMeters: 4)
        XCTAssertTrue(frozen === activated)
        await owner.stop()
        let stopped = await owner.beginTick(5, requesting: next, relativeTo: shifted, maximumAxisOffsetMeters: 4)
        XCTAssertNil(stopped)
        try await stream.update([])
    }

    func testFailedReplacementKeepsVisibleGenerationAndRecoversOnExplicitRetry() async throws {
        let loader = ReplacementRecoveryLoader()
        let stream = try XCTUnwrap(Generation.makeValidatedStream(maximumSectors: 2, maximumSectorBytes: 64,
                                                                   maximumResidentBytes: 128,
                                                                   maximumConcurrentLoads: 2) {
            try await loader.load($0)
        })
        let old = try FixtureFactory.request(index: 1, count: 5, generationID: 1)
        let replacement = try FixtureFactory.request(index: 1, count: 5, generationID: 2)

        try await stream.update([old])
        await stream.waitForLoads()
        let originalPayload = await stream.payload(for: old)
        let original = try XCTUnwrap(originalPayload)
        let originalRevision = WorldSectorComponentRevision(manifest: original.manifest)
        XCTAssertEqual(original.render.revision, originalRevision)
        XCTAssertEqual(original.collision.revision, originalRevision)
        XCTAssertEqual(original.walkability.revision, originalRevision)

        try await stream.update([old, replacement])
        await stream.waitForLoads()

        let afterFailure = await stream.payload(for: old)
        let failedReplacement = await stream.payload(for: replacement)
        let failure = await stream.loadError(for: replacement)
        let failedUsage = await stream.usage
        XCTAssertEqual(afterFailure?.manifest.generationID, 1,
                       "A failed replacement discarded the last visible generation")
        XCTAssertEqual(afterFailure?.render.revision, originalRevision)
        XCTAssertEqual(afterFailure?.collision.revision, originalRevision)
        XCTAssertEqual(afterFailure?.walkability.revision, originalRevision)
        XCTAssertNil(failedReplacement, "A failed generation became visible")
        XCTAssertEqual(failure as? FixtureFailure, .unavailable)
        XCTAssertEqual(failedUsage.residentCount, 1)
        XCTAssertEqual(failedUsage.residentBytes, 64)
        XCTAssertEqual(failedUsage.loadingCount, 0)
        XCTAssertEqual(failedUsage.loadingBytes, 0)

        try await stream.update([old, replacement], retryFailedLoads: true)
        await stream.waitForLoads()
        let recoveredPayload = await stream.payload(for: replacement)
        let recovered = try XCTUnwrap(recoveredPayload)
        let recoveredUsage = await stream.usage
        let replacementAttempts = await loader.attempts()
        XCTAssertEqual(replacementAttempts, 2)
        XCTAssertEqual(recovered.manifest.generationID, 2)
        let recoveredRevision = WorldSectorComponentRevision(manifest: recovered.manifest)
        XCTAssertEqual(recovered.render.revision, recoveredRevision)
        XCTAssertEqual(recovered.collision.revision, recoveredRevision)
        XCTAssertEqual(recovered.walkability.revision, recoveredRevision)
        XCTAssertEqual(recoveredUsage.residentCount, 2)
        XCTAssertEqual(recoveredUsage.residentBytes, 128)
        XCTAssertEqual(recoveredUsage.loadingCount, 0)
        XCTAssertEqual(recoveredUsage.loadingBytes, 0)

        try await stream.update([replacement])
        let committed = await stream.payload(for: replacement)
        let retired = await stream.payload(for: old)
        let finalUsage = await stream.usage
        XCTAssertEqual(committed?.manifest.generationID, 2)
        XCTAssertNil(retired)
        XCTAssertEqual(finalUsage.residentCount, 1)
        XCTAssertEqual(finalUsage.residentBytes, 64)
        XCTAssertEqual(finalUsage.loadingCount, 0)
        XCTAssertEqual(finalUsage.loadingBytes, 0)
    }

    func testNewGenerationSupersedesAPendingLoadForTheSameSectorID() async throws {
        let loader = PendingReplacementLoader()
        let oldStarted = expectation(description: "old generation load started")
        let newStarted = expectation(description: "new generation load started")
        let stream = try XCTUnwrap(Generation.makeValidatedStream(maximumSectors: 2, maximumSectorBytes: 64,
                                                                   maximumResidentBytes: 128,
                                                                   maximumConcurrentLoads: 2) {
            try await loader.load($0, oldStarted: oldStarted, newStarted: newStarted)
        })
        let old = try FixtureFactory.request(index: 1, count: 5, generationID: 1)
        let replacement = try FixtureFactory.request(index: 1, count: 5, generationID: 2)

        try await stream.update([old])
        await fulfillment(of: [oldStarted], timeout: 3)
        try await stream.update([replacement])
        await fulfillment(of: [newStarted], timeout: 3)
        await loader.releaseOld()
        await stream.waitForLoads()

        let oldPayload = await stream.payload(for: old)
        let newPayload = await stream.payload(for: replacement)
        XCTAssertNil(oldPayload)
        XCTAssertEqual(newPayload?.manifest.generationID, 2)
        let usage = await stream.usage
        XCTAssertEqual(usage.residentCount, 1)
        XCTAssertEqual(usage.residentBytes, 64)
        XCTAssertEqual(usage.loadingBytes, 0)
    }

    private func playRoute(count: Int, indices: [Int]) throws -> [Double] {
        typealias Window = WorldSectorWindow<UInt64, Generation>
        let maximumBytes = 3 * 64
        var window = try XCTUnwrap(Window(maximumSectors: 3, maximumSectorBytes: 64,
                                          maximumResidentBytes: maximumBytes))
        var positions: [Double] = []
        positions.reserveCapacity(count)

        var selectedOwnerByBoundary: [UInt64: UInt64] = [:]
        for (step, index) in indices.enumerated() {
            let activeIndices = max(0, index - 1)...min(count - 1, index + 1)
            let requests = try activeIndices.map { try FixtureFactory.request(index: $0, count: count) }
            try window.reconcile(requests, validate: Generation.matches) { request in
                try FixtureFactory.generation(index: Int(request.id), count: count)
            }

            let center = try XCTUnwrap(window.payload(for: UInt64(index)))
            let player = try XCTUnwrap(center.manifest.origin.offset(by: [0.25, 0, 0]))
            let camera = try XCTUnwrap(player.offset(by: [0, 2, -5]))
            let playerLocal = try XCTUnwrap(player.relative(to: center.manifest.origin,
                                                            maximumAxisOffsetMeters: 101))
            let cameraLocal = try XCTUnwrap(camera.relative(to: center.manifest.origin,
                                                            maximumAxisOffsetMeters: 101))
            XCTAssertEqual(cameraLocal - playerLocal, [0, 2, -5])
            XCTAssertLessThanOrEqual(window.residentCount, 3)
            XCTAssertLessThanOrEqual(window.residentBytes, maximumBytes)

            let residentGenerations = try activeIndices.map { id -> Generation in
                try XCTUnwrap(window.payload(for: UInt64(id)))
            }
            let spawnCandidates = residentGenerations.flatMap {
                $0.render.payload.boundarySpawnCandidates
            }
            let candidatesByBoundary = Dictionary(grouping: spawnCandidates, by: \.id)
            var currentOwners: [UInt64: UInt64] = [:]
            for (_, candidates) in candidatesByBoundary {
                let declaringSectors = Set(candidates.map(\.ownerSectorID))
                XCTAssertEqual(declaringSectors.count, candidates.count,
                               "a sector declares a shared boundary fixture only once")
                XCTAssertTrue(declaringSectors.isSubset(of: Set(activeIndices.map(UInt64.init))))
            }
            for (leftIndex, rightIndex) in zip(activeIndices, activeIndices.dropFirst()) {
                let boundaryID = UInt64(rightIndex)
                let candidates = candidatesByBoundary[boundaryID] ?? []
                XCTAssertEqual(candidates.count, 2, "both sectors declare the shared boundary fixture")
                XCTAssertEqual(Set(candidates.map(\.worldX)).count, 1,
                               "the two declarations refer to the same world position")
                XCTAssertEqual(Set(candidates.map(\.ownerSectorID)), Set([UInt64(leftIndex), UInt64(rightIndex)]))
                let owner = UInt64(leftIndex)
                XCTAssertEqual(candidates.filter { $0.ownerSectorID == owner }.count, 1,
                               "the lower sector owns the shared boundary fixture")
                currentOwners[boundaryID] = owner
            }
            for (boundaryID, owner) in currentOwners {
                if let previousOwner = selectedOwnerByBoundary[boundaryID] {
                    XCTAssertEqual(owner, previousOwner, "ownership remains stable after re-entry")
                }
                selectedOwnerByBoundary[boundaryID] = owner
            }
            for pair in zip(residentGenerations, residentGenerations.dropFirst()) {
                let (left, right) = pair
                XCTAssertTrue(left.manifest.connects(to: right.manifest))
                XCTAssertTrue(left.manifest.sharesBoundaryFace(with: right.manifest))
                XCTAssertEqual(left.render.payload.maximumX, right.render.payload.minimumX)
                XCTAssertEqual(left.collision.payload.maximumX, right.collision.payload.minimumX)
                XCTAssertEqual(left.walkability.payload.maximumX, right.walkability.payload.minimumX)
                XCTAssertEqual(left.render.revision, left.collision.revision)
                XCTAssertEqual(left.render.revision, left.walkability.revision)
                XCTAssertEqual(left.collision.payload.maximumX, left.walkability.payload.maximumX)
                XCTAssertEqual(left.render.payload.maximumX, left.manifest.origin.meters.x + Self.sectorWidth)
            }

            positions.append(player.meters.x)

            if step + 1 < indices.count {
                let nextIndex = indices[step + 1]
                guard abs(nextIndex - index) == 1 else { continue }
                let seamOffset = nextIndex > index ? Self.sectorWidth + 0.25 : -0.25
                let seamPoint = try XCTUnwrap(center.manifest.origin.offset(by: [seamOffset, 0, 0]))
                let nextManifest = try FixtureFactory.manifest(index: nextIndex, count: count)
                let beforeLocal = try XCTUnwrap(seamPoint.relative(to: center.manifest.origin,
                                                                   maximumAxisOffsetMeters: 101))
                let afterLocal = try XCTUnwrap(seamPoint.relative(to: nextManifest.origin,
                                                                  maximumAxisOffsetMeters: 101))
                XCTAssertEqual(Double(beforeLocal.x) + center.manifest.origin.meters.x,
                               seamPoint.meters.x, accuracy: 0.000_1)
                XCTAssertEqual(Double(afterLocal.x) + nextManifest.origin.meters.x,
                               seamPoint.meters.x, accuracy: 0.000_1)
                let seamCamera = try XCTUnwrap(seamPoint.offset(by: [0, 2, -5]))
                let beforeCamera = try XCTUnwrap(seamCamera.relative(to: center.manifest.origin,
                                                                      maximumAxisOffsetMeters: 101))
                let afterCamera = try XCTUnwrap(seamCamera.relative(to: nextManifest.origin,
                                                                     maximumAxisOffsetMeters: 101))
                XCTAssertEqual(beforeCamera - beforeLocal, [0, 2, -5])
                XCTAssertEqual(afterCamera - afterLocal, [0, 2, -5])
            }
        }
        return positions
    }
}
