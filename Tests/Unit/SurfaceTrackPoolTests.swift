import AegisCore
import XCTest

final class SurfaceTrackPoolTests: XCTestCase {
    private func manifest(_ id: UInt64, generation: UInt64 = 1, x: Double = 0) throws -> WorldSectorManifest {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12 + x,0,1e12]))
        let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: [-3,-1,-3], maximum: [3,1,3]))
        return try WorldSectorManifest(sectorID: id, generationID: generation,
            origin: origin, localBounds: bounds, residentBytes: 1)
    }

    private func hit(_ pool: inout SurfaceTrackPool, _ source: SurfaceTrackPool.Source,
                     _ receiver: SurfaceTrackPool.Receiver, _ id: UInt64,
                     origin: WorldPosition, x: Double = 0, material: SurfaceStep.Material = .timber,
                     grounded: Bool = true) throws -> SurfaceTrackPool.Strike? {
        let position = try XCTUnwrap(origin.offset(by: [x,0,0]))
        return pool.contact(source: source, receiver: receiver, id: id, grounded: grounded, at: position,
            origin: origin, maximumAxisOffsetMeters: 32, heading: 0.25, material: material,
            localWetness: 0, force: 1, footwear: .soft, action: .walk)
    }

    func testIndependentCarriersAndPressureDoNotChangeTransfer() throws {
        let sector = try manifest(1)
        var pool = try XCTUnwrap(SurfaceTrackPool(namespace: 1, maximumSources: 2,
                                                  maximumReceivers: 1, maximumSubmittedMarks: 16))
        let left = try XCTUnwrap(pool.admitSource(id: 4, seed: 1))
        let right = try XCTUnwrap(pool.admitSource(id: 2, seed: 1))
        let ground = try XCTUnwrap(pool.admitReceiver(sector))
        XCTAssertNil(pool.admitSource(id: 3, seed: 1))
        XCTAssertNil(pool.admitReceiver(try manifest(2)))
        XCTAssertEqual(try hit(&pool, left, ground, 1, origin: sector.origin, material: .shallowWater)?.cue.wetness, 1)
        XCTAssertEqual(try hit(&pool, right, ground, 1, origin: sector.origin)?.cue.wetness, 0)
        let wet = try XCTUnwrap(hit(&pool, left, ground, 2, origin: sector.origin, x: 1))
        XCTAssertNil(try hit(&pool, left, ground, 2, origin: sector.origin))
        XCTAssertNil(try hit(&pool, right, ground, 2, origin: sector.origin, grounded: false))
        XCTAssertEqual(try hit(&pool, right, ground, 2, origin: sector.origin, material: .shallowWater)?.cue.wetness, 1)
        XCTAssertEqual(try hit(&pool, right, ground, 3, origin: sector.origin, x: -1)?.cue.wetness, 1)
        let marks = try XCTUnwrap(pool.marks(relativeTo: sector.origin, maximumAxisOffsetMeters: 32, submissionLimit: 16))
        XCTAssertEqual(marks.map(\.source.id), [2,4])
        XCTAssertEqual(marks.last?.localPosition, wet.localPosition)
        XCTAssertEqual(marks.last?.contactID, wet.cue.id)
        XCTAssertEqual(pool.marks(relativeTo: sector.origin, maximumAxisOffsetMeters: 32, submissionLimit: 1),
                       [marks[0]])
        XCTAssertEqual(pool.marks(relativeTo: sector.origin, maximumAxisOffsetMeters: 32, submissionLimit: 0), [])
        XCTAssertEqual(pool.marks(relativeTo: sector.origin, maximumAxisOffsetMeters: 32, submissionLimit: 16), marks)
        XCTAssertFalse(pool.advance(seconds: .nan))
        XCTAssertTrue(pool.advance(seconds: 8))
        XCTAssertEqual(pool.marks(relativeTo: sector.origin, maximumAxisOffsetMeters: 32, submissionLimit: 16)?.map(\.strength),
                       [0.5,0.5])
    }

    func testGenerationRetirementAndSourceReuseRejectStaleHandles() throws {
        let old = try manifest(7)
        let replacement = try manifest(7, generation: 2)
        let adjacent = try manifest(8, x: 6)
        var pool = try XCTUnwrap(SurfaceTrackPool(namespace: 12, maximumSources: 1,
                                                  maximumReceivers: 2, maximumSubmittedMarks: 8))
        let foot = try XCTUnwrap(pool.admitSource(id: 99, seed: 7))
        let a = try XCTUnwrap(pool.admitReceiver(old))
        let b = try XCTUnwrap(pool.admitReceiver(adjacent))
        XCTAssertNil(pool.admitReceiver(replacement))
        XCTAssertNotNil(try hit(&pool, foot, a, 1, origin: old.origin, material: .shallowWater))
        XCTAssertNotNil(try hit(&pool, foot, a, 2, origin: old.origin, x: 1))
        XCTAssertNil(try hit(&pool, foot, b, 3, origin: old.origin))
        let crossing = try XCTUnwrap(hit(&pool, foot, b, 3, origin: old.origin, x: 6))
        XCTAssertEqual(crossing.cue.wetness, 0.75)
        XCTAssertTrue(pool.unloadReceiver(a))
        let next = try XCTUnwrap(pool.admitReceiver(replacement))
        XCTAssertFalse(pool.unloadReceiver(a))
        XCTAssertNil(try hit(&pool, foot, a, 4, origin: old.origin))
        XCTAssertEqual(try hit(&pool, foot, next, 4, origin: old.origin)?.cue.wetness, 0.5625)
        let rebased = try XCTUnwrap(pool.marks(relativeTo: adjacent.origin, maximumAxisOffsetMeters: 1,
                                               submissionLimit: 8))
        XCTAssertEqual(rebased.map(\.contactID), [3])
        XCTAssertEqual(rebased.first?.localPosition, .zero)
        XCTAssertEqual(rebased.first?.receiver, b)
        let full = try XCTUnwrap(pool.marks(relativeTo: old.origin, maximumAxisOffsetMeters: 16, submissionLimit: 8))
        XCTAssertEqual(full.map(\.receiver.generationID), [1,2])
        XCTAssertEqual(full.map(\.contactID), [3,4])
        XCTAssertTrue(pool.removeSource(foot))
        let newFoot = try XCTUnwrap(pool.admitSource(id: 99, seed: 7))
        XCTAssertFalse(pool.removeSource(foot))
        XCTAssertNil(try hit(&pool, foot, next, 1, origin: old.origin))
        XCTAssertEqual(try hit(&pool, newFoot, next, 1, origin: old.origin)?.cue.wetness, 0)
        XCTAssertEqual(pool.marks(relativeTo: old.origin, maximumAxisOffsetMeters: 16, submissionLimit: 8), [])
    }
}
