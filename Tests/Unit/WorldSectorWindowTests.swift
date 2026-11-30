import AegisCore
import XCTest

final class WorldSectorWindowTests: XCTestCase {
    private typealias Window = WorldSectorWindow<Int, Int>
    private enum FixtureError: Error { case missingSector }

    private func sector(_ index: Int, bytes: Int = 100) throws -> Window.Request {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12 + Double(index) * 100, 0, 0]))
        return .init(id: index, origin: origin, residentBytes: bytes)
    }

    func testConnectedRouteKeepsTheSameActiveBudgetAcrossWorldExtents() throws {
        for size in [5, 5_000] {
            var window = try XCTUnwrap(Window(maximumSectors: 3, maximumSectorBytes: 100, maximumResidentBytes: 300))
            var loads = 0
            for index in 0..<size {
                let first = max(0, index - 1)
                let last = min(size - 1, index + 1)
                let requests = try (first...last).map { try sector($0) }
                try window.reconcile(requests) { request in
                    loads += 1
                    return request.id
                }
                XCTAssertEqual(window.residentCount, requests.count)
                XCTAssertEqual(window.residentBytes, window.residentCount * 100)
                XCTAssertLessThanOrEqual(window.residentBytes, 300)
                XCTAssertEqual(window.payload(for: index), index)
                if index > 1 { XCTAssertNil(window.payload(for: index - 2)) }
                let origin = try sector(index).origin
                for request in requests {
                    let expected = Float((request.id - index) * 100)
                    XCTAssertEqual(window.localOrigin(for: request.id, relativeTo: origin,
                                                      maximumAxisOffsetMeters: 100), [expected, 0, 0])
                }
                if index > 0 {
                    let boundary = try XCTUnwrap(origin.offset(by: [0.25, 0, 0]))
                    let previous = try sector(index - 1).origin
                    XCTAssertEqual(boundary.relative(to: previous, maximumAxisOffsetMeters: 101)?.x, 100.25)
                    XCTAssertEqual(boundary.relative(to: origin, maximumAxisOffsetMeters: 101)?.x, 0.25)
                }
            }
            XCTAssertEqual(loads, size)
        }
    }

    func testInvalidRequestsDoNotChangeTheResidentWindowOrCallTheLoader() throws {
        var window = try XCTUnwrap(Window(maximumSectors: 2, maximumSectorBytes: 100, maximumResidentBytes: 150))
        try window.reconcile([sector(0)]) { $0.id }
        let invalid: [([Window.Request], Window.Rejection)] = try [
            ([sector(0), sector(1), sector(2)], .tooManySectors),
            ([sector(0), sector(0)], .duplicateSector),
            ([sector(1, bytes: 0)], .invalidSectorCost),
            ([sector(1, bytes: 101)], .invalidSectorCost),
            ([sector(1), sector(2)], .windowBudgetExceeded),
            ([sector(0, bytes: 50)], .changedResidentSector)
        ]
        for (request, rejection) in invalid {
            XCTAssertThrowsError(try window.reconcile(request) { _ in
                XCTFail("Loader invoked for an invalid request")
                return -1
            }) { XCTAssertEqual($0 as? Window.Rejection, rejection) }
            XCTAssertEqual(window.residentCount, 1)
            XCTAssertEqual(window.residentBytes, 100)
            XCTAssertEqual(window.payload(for: 0), 0)
        }
    }

    func testLoadFailureKeepsPartialProgressAndRetryFillsOnlyTheMissingSector() throws {
        var window = try XCTUnwrap(Window(maximumSectors: 3, maximumSectorBytes: 100, maximumResidentBytes: 300))
        try window.reconcile([sector(1), sector(2)]) { $0.id }
        let next = try [sector(2), sector(3), sector(4)]
        XCTAssertThrowsError(try window.reconcile(next) { request in
            if request.id == 4 { throw FixtureError.missingSector }
            return request.id
        })
        XCTAssertNil(window.payload(for: 1))
        XCTAssertEqual(window.payload(for: 2), 2)
        XCTAssertEqual(window.payload(for: 3), 3)
        XCTAssertEqual(window.residentBytes, 200)
        try window.reconcile(next) { request in
            XCTAssertEqual(request.id, 4)
            return request.id
        }
        XCTAssertEqual(window.residentBytes, 300)
        try window.reconcile([]) { _ in XCTFail("Unexpected load"); return -1 }
        XCTAssertEqual(window.residentCount, 0)
        XCTAssertEqual(window.residentBytes, 0)
    }
}
