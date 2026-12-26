import AegisCore
import simd
import XCTest

final class HairlineSectionTests: XCTestCase {
    private typealias Guide = HairlineGuide
    private typealias Cut = HairlineGuide.Section
    private typealias V = SIMD3<Float>

    // A plane z = slope*y + bias, split into two triangles. The middle
    // section hits both diagonals exactly. The other two hit their interiors.
    private func surface(_ slope: Float, _ bias: Float = 0, turn: simd_quatf = .init(angle: 0, axis: [0,1,0]),
                         start: Float = -0.04, end: Float = 0.04, copies: Int = 1) throws -> SceneMesh {
        let vertices = [SIMD2<Float>(-0.04,start),[0.04,start],[0.04,end],[-0.04,end]].map { uv in
            SceneMesh.Vertex(position: turn.act([uv.x,uv.y,uv.y*slope+bias]),
                             normal: turn.act([0,0,1]), uv: .zero)
        }
        let quad: [UInt16] = [0,1,2,0,2,3]
        let indices = Array(repeating: quad, count: copies).flatMap { $0 }
        return try XCTUnwrap(SceneMesh(vertices: vertices, indices: indices, linearColor: .one))
    }

    private func sections(_ xs: [Float] = [-0.01,0,0.01], turn: simd_quatf = .init(angle: 0, axis: [0,1,0]),
                          depth: Float = 0) throws -> [Cut] {
        try xs.map { x in
            let near = try XCTUnwrap(Guide.Root(position: turn.act([x,0,depth]), inward: turn.act([0,1,0])))
            return try XCTUnwrap(Cut(near: near, outward: turn.act([0,0,1])))
        }
    }

    func testFitsTheVisibleCrossingInBindSpaceAtAnExactBudget() throws {
        for angle: Float in [0, 0.75, -.pi/2] {
            let turn = simd_quatf(angle: angle, axis: [0,1,0])
            let cuts = try sections(turn: turn,depth: -0.003)
            let face = try surface(0.25,0.004,turn: turn)
            let hair = try surface(0.75,0.002,turn: turn)
            let back = try surface(0,-0.003,turn: turn)
            func fit(_ budget: Int, _ swap: Bool) -> [Guide.Root]? {
                Guide.crossingRoots(at: cuts, skin: swap ? [back,face] : [face,back], cap: [hair],
                                    radiusMetres: 0.015, maximumTriangleTests: budget)
            }
            XCTAssertNil(fit(17,false))
            let roots = try XCTUnwrap(fit(18,false))
            let other = try XCTUnwrap(fit(18,true))
            XCTAssertEqual(roots.count,3)
            XCTAssertEqual(roots.map(\.position),other.map(\.position))
            let guide = try XCTUnwrap(Guide(roots: roots))
            for (i,r) in roots.enumerated() {
                let expected = turn.act([Float(i-1)*0.01,0.004,0.005])
                XCTAssertLessThan(simd_distance(r.position,expected),1e-7)
                XCTAssertLessThan(simd_distance(r.inward,turn.act([0,1,0])),1e-6)
            }
            let inside = roots[1].position + roots[1].inward*0.002
            XCTAssertEqual(try XCTUnwrap(guide.distance(at: inside)),0.002,accuracy: 1e-6)
        }
    }

    func testRefusesAnAmbiguousOrUnsupportedSectionAndCanRecover() throws {
        let skin = try surface(0)
        let hair = try surface(0.5)
        let cuts = try sections()
        func fit(_ face: [SceneMesh], _ cap: [SceneMesh], _ r: Float = 0.015) -> [Guide.Root]? {
            Guide.crossingRoots(at: cuts,skin: face,cap: cap,radiusMetres: r,maximumTriangleTests: 100_000)
        }
        XCTAssertNil(fit([], [hair]))
        XCTAssertNil(fit([skin], []))
        XCTAssertNil(fit([skin], [skin]))
        XCTAssertNil(try fit([skin],[surface(0.5,0.02)]))
        XCTAssertNil(try fit([skin],[surface(-0.5)]))
        XCTAssertNil(try fit([skin],[surface(0.5),surface(-0.5,-0.003)]))
        XCTAssertNil(try fit([skin],[surface(0.5),surface(-0.5)]))
        XCTAssertNil(try fit([skin],[surface(0.5,0,start: -0.0001)]))
        XCTAssertNil(try fit([skin,surface(0,0.021)],[hair]))
        XCTAssertNil(try fit([skin],[surface(0.5,0,copies: 90)]))
        XCTAssertNil(try fit([skin],[surface(0.5,0,copies: 18)]))
        XCTAssertNil(fit(Array(repeating: skin, count: 17),[hair]))
        for invalid: Float in [.nan,.infinity,-.infinity,0,0.05001] {
            XCTAssertNil(fit([skin],[hair],invalid))
        }
        let old = try XCTUnwrap(fit([skin],[hair]))
        let shared = try XCTUnwrap(fit([skin],[hair,hair]))
        XCTAssertEqual(shared.map(\.position),old.map(\.position))
        let rotated = simd_quatf(angle: .pi/2, axis: [0,1,0])
        XCTAssertNil(try fit([skin],[surface(0,turn: rotated)]))
    }

    func testATouchCannotBorrowTheSignChangeOfACrossingBeyondTheSearchDepth() throws {
        let b: Float = 0.009765625
        let skin = try [surface(0,b),surface(1,b)]
        let cap = try [surface(0.5,b),surface(2,b-0.0001220703125)]
        // The skin lies in front on both sides of the first touch.
        // A second intersection outside the search depth swaps the order
        // before the support sample a quarter millimetre further in.
        XCTAssertNil(try Guide.crossingRoots(at: sections(),skin: skin,cap: cap,
            radiusMetres: 0.0098, maximumTriangleTests: 24))
    }

    func testAnUnrelatedPatchCannotSupplyMissingSupport() throws {
        let probes = try sections()
        let face = try surface(0)
        let first = try surface(0.5, end: 0.00005)
        let second = try surface(0.5, start: 0.00015)
        let detached = try surface(0.5, 0.001, start: 0.00005)
        for pair in [[first,second],[detached,first]] {
            XCTAssertNil(Guide.crossingRoots(at: probes,skin: [face],cap: pair,
                radiusMetres: 0.01,maximumTriangleTests: 18))
        }
        let adjacent = try surface(0.5, start: 0.00005)
        XCTAssertNotNil(Guide.crossingRoots(at: probes,skin: [face],cap: [first,adjacent],
            radiusMetres: 0.01,maximumTriangleTests: 18))
    }

    func testAVertexOnTheCutCanOccludeTheRoot() throws {
        let probes = try sections()
        let face = try surface(0)
        let hair = try surface(0.5)
        func contact(_ depth: Float) throws -> SceneMesh {
            let tips: [V] = [[0,0,depth],[0.006,-0.004,depth],[0.006,0.004,depth]]
            let vertices = tips.map { SceneMesh.Vertex(position: $0,normal: [0,0,1],uv: .zero) }
            return try XCTUnwrap(SceneMesh(vertices: vertices,indices: [0,1,2],linearColor: .one))
        }
        XCTAssertNil(try Guide.crossingRoots(at: probes,skin: [face,contact(0.003)],cap: [hair],
            radiusMetres: 0.01,maximumTriangleTests: 15))
        for depth: Float in [-0.002,0] {
            XCTAssertNotNil(try Guide.crossingRoots(at: probes,skin: [face,contact(depth)],cap: [hair],
                radiusMetres: 0.01,maximumTriangleTests: 15))
        }
    }

    func testDetachedCapStartingExactlyAtTheSampleCannotSupplyTheLostDirection() throws {
        let probes = try sections([-0.01,0.01])
        let skin = try [surface(0,start: -0.03125,end: 0.03125),
                        surface(7.8125,0.001953125,start: -0.03125,end: 0.03125)]
        let cap = try [surface(3.90625,0.0009765625,start: -0.03125,end: 0.03125),
                       surface(7.8125,0.003,start: 0,end: 0.03125)]
        XCTAssertNil(Guide.crossingRoots(at: probes,skin: skin,cap: cap,
            radiusMetres: 0.001953125,maximumTriangleTests: 16))
    }

    func testGuardsTheWholeCutListAndNormal() throws {
        let seed = try XCTUnwrap(Guide.Root(position: .zero, inward: [0,1,0]))
        let invalid: [V] = [.zero,[1,1,0],[0,1,0],[0.99,0.00999,0],[.nan,0,1],[0,.infinity,1],[0,0,-.infinity]]
        for n in invalid { XCTAssertNil(Cut(near: seed,outward: n)) }
        let face = try surface(0), hair = try surface(1)
        let cuts = try sections()
        for probes in [[],[cuts[0]],[cuts[0],cuts[0]],Array(repeating: cuts[0],count: 97),
                       try sections([-0.01,0,0.051]), try sections(depth: 0.03)] {
            XCTAssertNil(Guide.crossingRoots(at: probes,skin: [face],cap: [hair],radiusMetres: 0.01,
                                             maximumTriangleTests: Int.max))
        }
        XCTAssertNil(Guide.crossingRoots(at: cuts,skin: [face],cap: [hair],radiusMetres: 0.01,
                                         maximumTriangleTests: Int.min))
        XCTAssertNotNil(Guide.crossingRoots(at: cuts,skin: [face],cap: [hair],radiusMetres: 0.01,
                                            maximumTriangleTests: Int.max))
    }
}
