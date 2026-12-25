import AegisCore
import XCTest

final class WorldSectorQualifiedLookupTests: XCTestCase {
    private typealias Window = WorldSectorWindow<Int, Int>
    private typealias Stream = WorldSectorStream<Int, Int>
    private enum MissingPayload: Error { case absent }

    func testWindowQualifiedLookupRejectsConflictingRequestEvenWithMatchingKey() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [500, 0, 0]))
        let shifted = try XCTUnwrap(WorldPosition(meters: [501, 0, 0]))
        let request = Window.Request(id: 1, origin: origin, residentBytes: 16, generationID: 7)
        let wrongOrigin = Window.Request(id: 1, origin: shifted, residentBytes: 16, generationID: 7)
        let wrongBytes = Window.Request(id: 1, origin: origin, residentBytes: 15, generationID: 7)
        var window = try XCTUnwrap(Window(maximumSectors: 2, maximumSectorBytes: 16, maximumResidentBytes: 32))
        try window.reconcile([request]) { _ in 42 }
        XCTAssertEqual(window.payload(for: request), 42)
        XCTAssertEqual(window.localOrigin(for: request, relativeTo: shifted, maximumAxisOffsetMeters: 10), [-1, 0, 0])
        for mismatch in [wrongOrigin, wrongBytes] {
            XCTAssertNil(window.payload(for: mismatch))
            XCTAssertNil(window.localOrigin(for: mismatch, relativeTo: shifted, maximumAxisOffsetMeters: 10))
        }
        XCTAssertEqual(window.payload(for: request.id, generationID: request.generationID), 42)
        XCTAssertEqual(window.residentBytes, 16)
    }

    func testStreamQualifiedLookupAndErrorUseFullRequestIdentity() async throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [500, 0, 0]))
        let shifted = try XCTUnwrap(WorldPosition(meters: [501, 0, 0]))
        let request = Stream.Request(id: 1, origin: origin, residentBytes: 16, generationID: 7)
        let failed = Stream.Request(id: 2, origin: origin, residentBytes: 16, generationID: 7)
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 16,
            maximumResidentBytes: 32, maximumConcurrentLoads: 1, load: {
                if $0.id == 2 { throw MissingPayload.absent }
                return 42
            }))
        try await stream.update([request, failed])
        await stream.waitForLoads()
        let value = await stream.payload(for: request)
        XCTAssertEqual(value, 42)
        let local = await stream.localOrigin(for: request, relativeTo: shifted, maximumAxisOffsetMeters: 10)
        XCTAssertEqual(local, [-1, 0, 0])
        let error = await stream.loadError(for: failed)
        XCTAssertNotNil(error)
        for mismatch in [
            Stream.Request(id: 1, origin: shifted, residentBytes: 16, generationID: 7),
            Stream.Request(id: 1, origin: origin, residentBytes: 15, generationID: 7)
        ] {
            let wrongValue = await stream.payload(for: mismatch)
            let wrongLocal = await stream.localOrigin(for: mismatch, relativeTo: shifted, maximumAxisOffsetMeters: 10)
            XCTAssertNil(wrongValue)
            XCTAssertNil(wrongLocal)
        }
        let wrongFailure = Stream.Request(id: 2, origin: shifted, residentBytes: 16, generationID: 7)
        let wrongError = await stream.loadError(for: wrongFailure)
        XCTAssertNil(wrongError)
        let correctError = await stream.loadError(for: failed)
        XCTAssertNotNil(correctError)
        try await stream.update([])
        let evicted = await stream.payload(for: request)
        XCTAssertNil(evicted)
    }
}
