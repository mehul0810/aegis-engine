import AegisCore
import simd
import XCTest
@testable import AegisMetal

final class StreetRigidFixtureTests: XCTestCase {
    func testPartFaceIdentitiesAreBoundedAndDistinct() throws {
        var ids=Set<UInt16>()
        for part in 0..<StreetRigidFixture.partCount {
            for face in 0..<StreetRigidFixture.facesPerPart {
                ids.insert(try XCTUnwrap(StreetRigidFixture.identity(part:part,face:face)))
            }
        }
        XCTAssertEqual(ids.count,66)
        XCTAssertEqual(ids.min(),1)
        XCTAssertEqual(ids.max(),66)
        XCTAssertNil(StreetRigidFixture.identity(part:-1,face:0))
        XCTAssertNil(StreetRigidFixture.identity(part:11,face:0))
        XCTAssertNil(StreetRigidFixture.identity(part:0,face:6))
    }
    func testCarSlotsRemainSameAcrossMotionAndMode() throws {
        var scene=StreetSimulation(layout:.testStreet).snapshot
        let original=try XCTUnwrap(StreetRenderer.rigidFixtureCarParts(scene))
        scene.car.position += [3,-2]; scene.car.heading = 0.47
        let moved=try XCTUnwrap(StreetRenderer.rigidFixtureCarParts(scene))
        scene.driving=true
        let driving=try XCTUnwrap(StreetRenderer.rigidFixtureCarParts(scene))
        XCTAssertEqual(original.count,11)
        XCTAssertEqual(moved.count,11)
        for i in 0..<11 {
            XCTAssertEqual(original[i].scaleMaterial,moved[i].scaleMaterial)
            XCTAssertEqual(original[i].color,moved[i].color)
            XCTAssertEqual(moved[i].originHeading,driving[i].originHeading)
            XCTAssertEqual(moved[i].scaleMaterial,driving[i].scaleMaterial)
        }
        XCTAssertEqual(StreetRenderer.rigidFixtureVertices().count,36)
    }
    func testInvalidCarPoseIsRejected() {
        var scene=StreetSimulation(layout:.testStreet).snapshot
        scene.car.position.x = .nan
        XCTAssertNil(StreetRenderer.rigidFixtureCarParts(scene))
        scene.car.position.x = 0; scene.car.heading = .infinity
        XCTAssertNil(StreetRenderer.rigidFixtureCarParts(scene))
        scene.car.heading = 0; scene.car.position.y = 1025
        XCTAssertNil(StreetRenderer.rigidFixtureCarParts(scene))
    }
}
