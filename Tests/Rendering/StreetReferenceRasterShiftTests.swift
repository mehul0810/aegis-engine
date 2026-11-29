import simd
import XCTest
@testable import AegisMetal

final class StreetReferenceRasterShiftTests: XCTestCase {
    func testShiftMovesRasterByRequestedPixelsWithoutChangingDepth() throws {
        let matrix=try XCTUnwrap(StreetReferenceRasterShift.matrix([0.25,-0.25],width:128,height:64))
        let clip=SIMD4<Float>(0.4,-0.2,0.7,2)
        let shifted=matrix*clip
        XCTAssertEqual((shifted.x/shifted.w-clip.x/clip.w)*64,0.25,accuracy:0.0001)
        XCTAssertEqual(-(shifted.y/shifted.w-clip.y/clip.w)*32,-0.25,accuracy:0.0001)
        XCTAssertEqual(shifted.z,clip.z)
        XCTAssertEqual(shifted.w,clip.w)
    }
    func testInvalidShiftsAndDimensionsAreRejected() {
        XCTAssertNil(StreetReferenceRasterShift.matrix([.nan,0],width:128,height:128))
        XCTAssertNil(StreetReferenceRasterShift.matrix([0,.infinity],width:128,height:128))
        XCTAssertNil(StreetReferenceRasterShift.matrix([0.5,0],width:128,height:128))
        XCTAssertNil(StreetReferenceRasterShift.matrix([0,-0.5],width:128,height:128))
        XCTAssertNil(StreetReferenceRasterShift.matrix(.zero,width:0,height:128))
        XCTAssertNil(StreetReferenceRasterShift.matrix(.zero,width:4097,height:128))
        XCTAssertNotNil(StreetReferenceRasterShift.matrix(.zero,width:128,height:128))
    }
}
