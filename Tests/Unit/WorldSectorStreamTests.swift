import AegisCore
import XCTest

final class WorldSectorStreamTests: XCTestCase, @unchecked Sendable {
    private typealias Stream = WorldSectorStream<Int, Int>
    private enum FixtureError: Error { case unavailable }

    private actor Loader {
        private var calls: [Int] = []
        private var gate: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var observedCancellation = false

        func load(_ id: Int, start: XCTestExpectation? = nil) async throws -> Int {
            calls.append(id)
            let attempt = calls.filter { $0 == id }.count
            if let start, attempt == 1 {
                start.fulfill()
                if !released { await withCheckedContinuation { gate = $0 } }
                observedCancellation = Task.isCancelled
            } else if id == 2 && attempt == 1 {
                throw FixtureError.unavailable
            }
            return id * 100 + attempt
        }

        func release() {
            released = true
            gate?.resume()
            gate = nil
        }

        func attempts(_ id: Int) -> Int { calls.filter { $0 == id }.count }
    }

    private func request(_ id: Int) throws -> Stream.Request {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12 + Double(id) * 100, 0, 0]))
        return .init(id: id, origin: origin, residentBytes: 100)
    }

    func testCanceledLoaderKeepsBudgetAndItsResultIsNeverAdmitted() async throws {
        let loader = Loader()
        let started = expectation(description: "the initial load has started")
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
                                         maximumResidentBytes: 100, maximumConcurrentLoads: 2) {
            try await loader.load($0.id, start: $0.id == 1 ? started : nil)
        })
        let first = try request(1)
        try await stream.update([first])
        await fulfillment(of: [started], timeout: 3)
        try await stream.update([request(2)])
        let pending = await stream.usage
        XCTAssertEqual(pending.loadingBytes, 100)
        XCTAssertEqual(pending.loadingCount, 1)
        XCTAssertEqual(pending.residentCount, 0)
        let premature = await loader.attempts(2)
        XCTAssertEqual(premature, 0)

        // Reenter before the old task returns. The old result is still obsolete.
        try await stream.update([first])
        await loader.release()
        await stream.waitForLoads()
        let visible = await stream.payload(for: 1)
        let cancellation = await loader.observedCancellation
        let settled = await stream.usage
        XCTAssertEqual(visible, 102)
        XCTAssertTrue(cancellation)
        XCTAssertEqual(settled.loadingCount, 0)
        XCTAssertEqual(settled.loadingBytes, 0)
        XCTAssertEqual(settled.residentBytes, 100)
        XCTAssertEqual(settled.residentCount, 1)
    }

    func testFailedLoadCanRetryWithoutReloadingResidents() async throws {
        let loader = Loader()
        let stream = try XCTUnwrap(Stream(maximumSectors: 3, maximumSectorBytes: 100,
                                         maximumResidentBytes: 300, maximumConcurrentLoads: 2) {
            try await loader.load($0.id)
        })
        let first = try request(1)
        let second = try request(2)
        try await stream.update([first, second])
        await stream.waitForLoads()
        let firstError = await stream.loadError(for: 2)
        XCTAssertEqual(firstError as? FixtureError, .unavailable)

        do {
            try await stream.update([second, second])
            XCTFail("duplicate sectors were accepted")
        } catch let error as WorldSectorWindow<Int, Int>.Rejection {
            XCTAssertEqual(error, .duplicateSector)
        }
        let retained = await stream.payload(for: 1)
        let retainedError = await stream.loadError(for: 2)
        XCTAssertEqual(retained, 101)
        XCTAssertEqual(retainedError as? FixtureError, .unavailable)

        let third = try request(3)
        try await stream.update([first, second, third])
        await stream.waitForLoads()
        let failedAttempts = await loader.attempts(2)
        XCTAssertEqual(failedAttempts, 1)
        try await stream.update([first, second, third], retryFailedLoads: true)
        await stream.waitForLoads()
        let visible = await stream.payload(for: 2)
        let final = await stream.usage
        let firstAttempts = await loader.attempts(1)
        let finalError = await stream.loadError(for: 2)
        let local = await stream.localOrigin(for: 3, relativeTo: second.origin, maximumAxisOffsetMeters: 101)
        XCTAssertEqual(visible, 202)
        XCTAssertEqual(firstAttempts, 1)
        XCTAssertEqual(final.residentCount, 3)
        XCTAssertEqual(final.residentBytes, 300)
        XCTAssertEqual(final.loadingCount, 0)
        XCTAssertNil(finalError)
        XCTAssertEqual(local, [100, 0, 0])
    }
}
