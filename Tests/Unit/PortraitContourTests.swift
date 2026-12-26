import AegisCore
import simd
import XCTest

final class PortraitContourTests: XCTestCase {
    func testControlMatchesSurfaceDifferentialAndRejectsFold() throws {
        let shift = try XCTUnwrap(SkinContour.Control(center: .zero, radii: .init(repeating: 0.01),
                                                     offset: [0.004, 0, 0]))
        let shape = try XCTUnwrap(SkinContour(controls: [shift]))
        let v = SceneMesh.Vertex(position: [0.004, 0.002, 0], normal: [1,0,0])
        let n = try XCTUnwrap(shape.apply(v)).normal
        func sample(_ y: Float) throws -> SIMD3<Float> {
            let d = SceneMesh.Vertex(position: v.position + [0,y,0], normal: v.normal)
            return try XCTUnwrap(shape.apply(d)).position
        }
        let t = try simd_normalize(sample(1e-5)-sample(-1e-5))
        XCTAssertEqual(simd_dot(n,t), 0, accuracy: 0.0001)
        XCTAssertEqual(shape.apply(v, strength: 0), v)
        let folded = try XCTUnwrap(SkinContour(controls: [shift,shift,shift]))
        XCTAssertNil(folded.apply(v))
        XCTAssertNil(shape.apply(v, strength: .nan))
        XCTAssertNil(SkinContour(controls: .init(repeating: shift, count: 33)))
        XCTAssertNil(SkinContour.Control(center: .zero, radii: [0,1,1], offset: .zero))
    }

    func testGuideEndsAndOverhangingRoot() throws {
        func root(_ x: Float, _ y: Float = 0) throws -> HairlineGuide.Root {
            try XCTUnwrap(.init(position: [x,y,0], inward: [0,0,1]))
        }
        let guide = try XCTUnwrap(HairlineGuide(roots: [root(0),root(0.01)]))
        XCTAssertNil(guide.distance(at: [-0.005,0,0]))
        XCTAssertNil(guide.distance(at: [0.02,0,0]))
        XCTAssertNil(guide.distance(at: [0.002,0,0.031]))
        XCTAssertEqual(guide.distance(at: [0.005,0,0.003]), 0.003)
        let bend = try XCTUnwrap(HairlineGuide(roots: [root(0),root(0.01),root(0.01,0.01),root(-0.005,0.01)]))
        XCTAssertEqual(bend.distance(at: [-0.005,0.01,0]), 0)
        XCTAssertEqual(bend.sample(at: [-0.005,0.01,0])?.endInset, 0)
        XCTAssertEqual(try XCTUnwrap(bend.sample(at: [0.01,0.008,0.004])).endInset, 0.017, accuracy: 1e-7)
        XCTAssertEqual(try XCTUnwrap(bend.sample(at: [0,0.01,0.002])).endInset, 0.005, accuracy: 1e-7)
        XCTAssertNil(bend.sample(at: [.nan,0,0]))
        XCTAssertNil(try HairlineGuide(roots: [root(0),root(0)]))
    }

    func testFiberRowsConformAtRootAndTaperWithoutDetachedCorners() throws {
        func station(_ y: Float) throws -> FiberCard.Station {
            try XCTUnwrap(.init(center: [0,y,0], normal: [0,0,1]))
        }
        let rows = try [station(0),station(0.005),station(0.01)]
        let card = try XCTUnwrap(FiberCard(stations: rows, rootWidth: 0.0006, lift: 0.002, taper: 0.25))
        for (i, w) in [(0,Float(0.0006)),(2,0.00015)] {
            let a = try XCTUnwrap(card.vertex(at: i, across: 0))
            let b = try XCTUnwrap(card.vertex(at: i, across: 1))
            XCTAssertEqual(simd_distance(a.position,b.position), w, accuracy: 1e-7)
            if i == 0 { XCTAssertEqual((a.position+b.position)*0.5, rows[i].center) }
        }
        XCTAssertNil(card.vertex(at: -1, across: 0))
        XCTAssertNil(card.vertex(at: 0, across: .nan))
        XCTAssertNil(FiberCard(stations: [rows[1],rows[1]], rootWidth: 0.001, lift: 0, taper: 1))
    }
}
