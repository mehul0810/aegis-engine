import AegisCore
import XCTest

final class TerrainReliefTests: XCTestCase {
    func testSharedEdgeAndInvalidRecovery() throws {
        XCTAssertNil(TerrainRelief(seed:0,wavelength:0,octaves:2))
        XCTAssertNil(TerrainRelief(seed:0,wavelength:100,octaves:7))
        let field = try XCTUnwrap(TerrainRelief(seed:73,wavelength:160,octaves:5))
        XCTAssertNil(field.sample([.nan,0]))
        XCTAssertNil(field.sample([0,.greatestFiniteMagnitude]))
        let other = try XCTUnwrap(TerrainRelief(seed:74,wavelength:160,octaves:5))
        XCTAssertNotEqual(field.sample([1,1]), other.sample([1,1]))
        XCTAssertNotEqual(field.sample([160,160]), field.sample([-160,-160]))
        for z in -20...20 {
            let p = SIMD2<Float>(-200,Float(z)*10)
            let value = try XCTUnwrap(field.sample(p))
            XCTAssertTrue((-1...1).contains(value))
            XCTAssertEqual(field.sample(SIMD2(-400,p.y)+[200,0]),value)
            XCTAssertEqual(try XCTUnwrap(field.sample(p+[0.001,0])),value,accuracy:0.001)
        }
    }

    func testSignedEllipticalProfile() throws {
        XCTAssertNil(TerrainRelief.Mound(center:.zero,radii:[1,-1],height:1))
        let cut = try XCTUnwrap(TerrainRelief.Mound(center:[1,2],radii:[2,4],height:-16))
        XCTAssertNil(cut.offset(at:[.infinity,0]))
        XCTAssertEqual(cut.offset(at:[1,2]),-16)
        XCTAssertEqual(cut.offset(at:[2,2]),-9)
        XCTAssertEqual(cut.offset(at:[1,6]),0)
        XCTAssertEqual(cut.offset(at:[-100,2]),0)
    }
}
