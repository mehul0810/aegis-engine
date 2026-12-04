import Foundation
import XCTest
@testable import AegisCore

final class SceneDocumentTests: XCTestCase {
    func testDecodesVersionedDataOnlySceneAndBuildsSnapshot() throws {
        let document = try SceneDocument.decode(Data(Self.source.utf8))
        XCTAssertEqual(document.views.count, 1)
        XCTAssertEqual(document.instances.count, 1)
        XCTAssertEqual(document.views[0].visibilityMask, .max)
        XCTAssertEqual(document.views[0].directionalLight?.intensity, 4)
        XCTAssertEqual(document.instances[0].meshIdentifier.rawValue, 9)

        let snapshot = try XCTUnwrap(document.makeSnapshot(frameIdentifier: 42))
        XCTAssertEqual(snapshot.frameIdentifier, 42)
        XCTAssertEqual(snapshot.interpolationAlpha, 0)
        XCTAssertEqual(snapshot.views[0].localCameraPosition(at: 0), .zero)
        XCTAssertEqual(snapshot.instances[0].localPosition(in: snapshot.views[0], at: 0), [2, 0, -3])
        XCTAssertEqual(snapshot.views[0].currentCameraPose.orientation.xyzw, [0, 0, 1, 0])
        XCTAssertEqual(snapshot.instances[0].currentPose.orientation.xyzw, [0, 1, 0, 0])
        XCTAssertNil(document.makeSnapshot(frameIdentifier: 42, interpolationAlpha: .nan))
    }

    func testRejectsEveryTruncatedPrefixOfAValidVersionedDocument() throws {
        let valid = Data(Self.source.utf8)
        XCTAssertLessThanOrEqual(valid.count, SceneDocument.maximumEncodedBytes)
        XCTAssertNoThrow(try SceneDocument.decode(valid))

        for byteCount in 0..<valid.count {
            XCTAssertThrowsError(try SceneDocument.decode(Data(valid.prefix(byteCount))),
                                 "Accepted truncated synthetic scene input at byte count \(byteCount)")
        }
    }

    func testRejectsOversizedMalformedAndUnsupportedDocuments() {
        XCTAssertThrowsError(try SceneDocument.decode(Data(repeating: 0, count: SceneDocument.maximumEncodedBytes + 1))) {
            XCTAssertEqual($0 as? SceneDocumentError, .tooLarge)
        }
        XCTAssertThrowsError(try SceneDocument.decode(Data("{".utf8))) {
            XCTAssertEqual($0 as? SceneDocumentError, .malformed)
        }

        let nestedArrays = String(repeating: "[", count: 20)
        let nestedClosures = String(repeating: "]", count: 20)
        let nested = #"{"schemaVersion":1,"views":[],"instances":[],"ignored":["#
            + nestedArrays + "0" + nestedClosures + "]}"
        XCTAssertThrowsError(try SceneDocument.decode(Data(nested.utf8))) {
            XCTAssertEqual($0 as? SceneDocumentError, .malformed)
        }

        let unsupported = Self.source.replacingOccurrences(of: "\"schemaVersion\":1",
                                                           with: "\"schemaVersion\":2")
        XCTAssertThrowsError(try SceneDocument.decode(Data(unsupported.utf8))) {
            XCTAssertEqual($0 as? SceneDocumentError, .unsupportedVersion(2))
        }
    }

    func testRequiresUTF8AndAcceptsUTF8BOM() throws {
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian,
                         .utf32, .utf32LittleEndian, .utf32BigEndian] {
            let encoded = try XCTUnwrap(Self.source.data(using: encoding))
            XCTAssertThrowsError(try SceneDocument.decode(encoded)) {
                XCTAssertEqual($0 as? SceneDocumentError, .malformed)
            }
        }

        let utf8BOM = Data([0xEF, 0xBB, 0xBF]) + Data(Self.source.utf8)
        XCTAssertNoThrow(try SceneDocument.decode(utf8BOM))

        let prefix = Data("{\"schemaVersion\":1,\"views\":[],\"instances\":[],\"ignored\":\"".utf8)
        let suffix = Data("\"}".utf8)
        let invalidUTF8: [[UInt8]] = [
            [0xC0, 0xAF], // Overlong encoding.
            [0xED, 0xA0, 0x80], // Surrogate code point.
            [0xF4, 0x90, 0x80, 0x80], // Above U+10FFFF.
            [0xE2, 0x82], // Truncated sequence.
            [0x80], // Continuation without a lead byte.
            [0x00] // Raw NUL, including UTF-16/32 structural bytes.
        ]
        for bytes in invalidUTF8 {
            XCTAssertThrowsError(try SceneDocument.decode(prefix + Data(bytes) + suffix)) {
                XCTAssertEqual($0 as? SceneDocumentError, .malformed)
            }
        }
    }

    func testRejectsHugeFixedVectorBeforeMaterializingItsComponents() {
        let oversizedVector = String(repeating: "0,", count: 1_999_999) + "0"
        let source = Self.viewRecord.replacingOccurrences(
            of: "\"positionMeters\":[1000000000000,0,1000000000000]",
            with: "\"positionMeters\":[\(oversizedVector)]"
        )
        let data = Data(Self.document(views: source, instances: "").utf8)
        XCTAssertLessThanOrEqual(data.count, SceneDocument.maximumEncodedBytes)
        XCTAssertThrowsError(try SceneDocument.decode(data)) {
            XCTAssertEqual($0 as? SceneDocumentError, .invalidScene)
        }
    }

    func testRejectsInvalidIdentifiersTransformsAndLocalBudgets() {
        let zeroMeshID = Self.source.replacingOccurrences(of: "\"meshIdentifier\":9",
                                                          with: "\"meshIdentifier\":0")
        XCTAssertThrowsError(try SceneDocument.decode(Data(zeroMeshID.utf8))) {
            XCTAssertEqual($0 as? SceneDocumentError, .invalidScene)
        }

        let badScale = Self.source.replacingOccurrences(of: "\"scale\":[1,1,1]",
                                                        with: "\"scale\":[0,1,1]")
        XCTAssertThrowsError(try SceneDocument.decode(Data(badScale.utf8))) {
            XCTAssertEqual($0 as? SceneDocumentError, .invalidScene)
        }

        let cameraOutsideOriginBudget = Self.source.replacingOccurrences(of: "\"maximumAxisOffsetMeters\":100",
                                                                         with: "\"maximumAxisOffsetMeters\":1")
        XCTAssertThrowsError(try SceneDocument.decode(Data(cameraOutsideOriginBudget.utf8))) {
            XCTAssertEqual($0 as? SceneDocumentError, .invalidScene)
        }
    }

    func testRejectsDuplicateRenderIdentifiersAndElementCountOverflow() {
        let duplicate = Self.document(views: Self.viewRecord,
                                      instances: Self.instanceRecord + "," + Self.instanceRecord)
        XCTAssertThrowsError(try SceneDocument.decode(Data(duplicate.utf8))) {
            XCTAssertEqual($0 as? SceneDocumentError, .invalidScene)
        }

        let noViews = Self.document(views: "", instances: "")
        XCTAssertThrowsError(try SceneDocument.decode(Data(noViews.utf8))) {
            XCTAssertEqual($0 as? SceneDocumentError, .invalidScene)
        }

        let tooManyViews = Self.document(
            views: Array(repeating: Self.viewRecord, count: SceneDocument.maximumViewCount + 1).joined(separator: ","),
            instances: ""
        )
        XCTAssertThrowsError(try SceneDocument.decode(Data(tooManyViews.utf8))) {
            XCTAssertEqual($0 as? SceneDocumentError, .invalidScene)
        }

        let tooManyInstances = Self.document(
            views: Self.viewRecord,
            instances: Array(repeating: Self.instanceRecord,
                             count: SceneDocument.maximumInstanceCount + 1).joined(separator: ",")
        )
        XCTAssertThrowsError(try SceneDocument.decode(Data(tooManyInstances.utf8))) {
            XCTAssertEqual($0 as? SceneDocumentError, .invalidScene)
        }
    }

    func testAcceptsMaximumSupportedInstanceCountWithinStructuralBudget() throws {
        let instances = (1...SceneDocument.maximumInstanceCount).map { identifier in
            Self.instanceRecord.replacingOccurrences(of: "\"identifier\":3",
                                                     with: "\"identifier\":\(identifier)")
        }.joined(separator: ",")
        let data = Data(Self.document(views: Self.viewRecord, instances: instances).utf8)
        XCTAssertLessThanOrEqual(data.count, SceneDocument.maximumEncodedBytes)

        let document = try SceneDocument.decode(data)
        XCTAssertEqual(document.instances.count, SceneDocument.maximumInstanceCount)
    }

    private static func document(views: String, instances: String) -> String {
        """
        {"schemaVersion":1,"views":[\(views)],"instances":[\(instances)]}
        """
    }

    private static let viewRecord = """
    {"identifier":1,"camera":{"positionMeters":[1000000000000,0,1000000000000],"orientationXYZW":[0,0,1,0]},"projection":{"verticalFieldOfViewRadians":1,"aspectRatio":1.7777778,"nearPlaneMeters":0.1,"farPlaneMeters":10000},"worldOriginMeters":[1000000000000,0,1000000000000],"maximumAxisOffsetMeters":100,"visibilityMask":18446744073709551615,"directionalLight":{"directionTowardLight":[0,1,0],"linearColor":[1,0.9,0.8],"intensity":4}}
    """

    private static let instanceRecord = """
    {"identifier":3,"entityIdentifier":7,"meshIdentifier":9,"positionMeters":[1000000000002,0,999999999997],"orientationXYZW":[0,1,0,0],"scale":[1,1,1],"visibilityMask":18446744073709551615}
    """

    private static let source = document(views: viewRecord, instances: instanceRecord)
}
