import AegisCore
import XCTest

final class TriangleRefinementTests: XCTestCase {
    func testAdjacentFacesShareOneSampleAndPreserveRanges() throws {
        let source: [UInt16] = [0,1,2,2,1,3]
        let plan = try XCTUnwrap(TriangleRefinement(vertexCount: 4, indices: source))
        XCTAssertEqual(plan, TriangleRefinement(vertexCount: 4, indices: source))
        XCTAssertEqual(plan.edges.count,5)
        XCTAssertEqual(plan.edges.map(\.smooth),[false,true,false,false,false])
        XCTAssertEqual(plan.indices,[0,4,6,4,1,5,6,5,2,4,5,6, 2,5,8,5,1,7,8,7,3,5,7,8])
        let folded = try XCTUnwrap(TriangleRefinement(vertexCount: 4, indices: source + [1,2,3]))
        XCTAssertFalse(folded.edges[1].smooth)
    }

    func testRefusesBadInputBeforeAllocationAndRecovers() {
        for data: [UInt16] in [[],[0,1],[0,1,3],[0,1,0],Array(repeating: 0,count: 12291)] {
            XCTAssertNil(TriangleRefinement(vertexCount: 3, indices: data))
        }
        XCTAssertNil(TriangleRefinement(vertexCount: Int.max, indices: [0,1,2]))
        XCTAssertNotNil(TriangleRefinement(vertexCount: 3, indices: [0,1,2]))
    }
}
