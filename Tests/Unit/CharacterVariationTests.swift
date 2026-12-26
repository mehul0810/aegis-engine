import AegisCore
import XCTest

final class CharacterVariationTests: XCTestCase {
    typealias Control = CharacterVariation.Control

    private var controls: [Control] {
        [
            Control(key: "jaw", group: 1, centers: [-34, 45, 0, -68, 0, 78], spread: 20)!,
            Control(key: "cheek.2", group: 1, centers: [0, -57, 70, 0, 0, 0], spread: 28)!,
            Control(key: "brow_1", group: 2, centers: [14, -30, 0], spread: 49)!,
            Control(key: "tip-X", group: .max, centers: [0], spread: 100)!
        ]
    }

    func testV1OffsetsMatchForwardShuffleReference() throws {
        let rig = try XCTUnwrap(CharacterVariation(controls: controls))
        // Computed independently with a full descending shuffle of each array.
        let rows: [(UInt64, UInt64, [Int])] = [
            (7, 1, [57, -57, 3, 80]), (7, 3, [12, 76, 58, 78]),
            (7, 8, [20, 84, -42, 88]), (0, 12, [-72, -15, -71, -65]),
            (.max, .max, [-49, 6, 4, -45]), (800000, 337, [-1, 51, 35, 60])
        ]
        for (seed, id, values) in rows {
            XCTAssertEqual(rig.offsets(seed: seed, actorID: id),
                           ["jaw": values[0], "cheek.2": values[1], "brow_1": values[2], "tip-X": values[3]])
        }
    }

    func testIndependentOfLoadOrderAndUnrelatedControls() throws {
        let original = try XCTUnwrap(CharacterVariation(controls: controls))
        let reordered = try XCTUnwrap(CharacterVariation(controls: controls.reversed()))
        let other = try XCTUnwrap(Control(key: "ear", group: 1, centers: [5, 3, -1, 2, 0, 3], spread: 21))
        let changed = try XCTUnwrap(CharacterVariation(controls: [other] + controls.dropFirst()))
        let ids: [UInt64] = [17, 1, 3, .max, 824, 7, 17]
        let expected = ids.map { original.offsets(seed: 98, actorID: $0) }
        for i in ids.indices.reversed() {
            let full = try XCTUnwrap(expected[i])
            XCTAssertEqual(reordered.offsets(seed: 98, actorID: ids[i]), full)
            let edited = try XCTUnwrap(changed.offsets(seed: 98, actorID: ids[i]))
            XCTAssertEqual(edited.filter { $0.key != "ear" }, full.filter { $0.key != "jaw" })
            XCTAssertNotEqual(original.offsets(seed: 99, actorID: ids[i]), full)
        }
    }

    func testColumnsRemainPairedAndBalancedForAllGroupSizes() throws {
        for count in 1...32 {
            let centers = Array(1...count)
            let rig = try XCTUnwrap(CharacterVariation(controls: [
                Control(key: "A", group: 4, centers: centers, spread: 0)!,
                Control(key: "B", group: 4, centers: centers.map { -$0 }, spread: 0)!
            ]))
            for block in 0..<5 {
                var seen = Set<Int>()
                for i in 1...count {
                    let values = try XCTUnwrap(rig.offsets(seed: 258, actorID: UInt64(count * block + i)))
                    let a = try XCTUnwrap(values["A"])
                    XCTAssertEqual(values["B"], -a)
                    XCTAssertTrue(seen.insert(a).inserted)
                }
                XCTAssertEqual(seen, Set(centers))
            }
        }
    }

    func testDistinctDesignsInFixedSample() throws {
        let keys = (0..<8).map { "feature\($0)" }
        let rig = try XCTUnwrap(CharacterVariation(controls: keys.enumerated().map {
            Control(key: $0.element, group: UInt32(1 + $0.offset / 2),
                    centers: [-68, -32, -10, 25, 47, 78], spread: 22)!
        }))
        var seen = Set<[Int]>()
        for id: UInt64 in 1...4096 {
            let values = try XCTUnwrap(rig.offsets(seed: 1234, actorID: id))
            let vector = keys.compactMap { values[$0] }
            XCTAssertEqual(vector.count, keys.count)
            XCTAssertTrue(vector.allSatisfy { (-90...100).contains($0) })
            XCTAssertTrue(seen.insert(vector).inserted)
        }
        XCTAssertEqual(seen.count, 4096)
    }

    func testBoundsAndFailureRecovery() throws {
        for key in ["", "a b", "a/b", "a\n", "a\0b", "ä", "a\u{301}", String(repeating: "x", count: 49)] {
            XCTAssertNil(Control(key: key, group: 1, centers: [0], spread: 0))
        }
        XCTAssertNil(Control(key: "A", group: 0, centers: [0], spread: 0))
        for centers in [[], [Int.max], [Int.min], [-81], [81], Array(repeating: 0, count: 33)] {
            XCTAssertNil(Control(key: "A", group: 1, centers: centers, spread: 20))
        }
        for limit in [Int.min, -1, 101, Int.max] {
            XCTAssertNil(Control(key: "A", group: 1, centers: [0], spread: limit))
        }
        XCTAssertNil(CharacterVariation(controls: []))
        XCTAssertNil(CharacterVariation(controls: controls, version: 2))
        XCTAssertNil(CharacterVariation(controls: controls + [controls[0]]))
        XCTAssertNil(CharacterVariation(controls: controls + [
            Control(key: "jaw", group: 3, centers: [0], spread: 10)!
        ]))
        XCTAssertNil(CharacterVariation(controls: controls + [
            Control(key: "chin", group: 1, centers: [0], spread: 10)!
        ]))
        let edge = try XCTUnwrap(Control(key: String(repeating: "x", count: 48), group: 1,
                                        centers: [-100, 100], spread: 0))
        let maximum = (2...129).map {
            Control(key: "C\($0)", group: UInt32($0), centers: Array(repeating: 80, count: 32), spread: 20)!
        }
        XCTAssertNil(CharacterVariation(controls: [edge] + maximum))
        let good = try XCTUnwrap(CharacterVariation(controls: [edge] + maximum.dropFirst()))
        XCTAssertNil(good.offsets(seed: 42, actorID: 0))
        let values = try XCTUnwrap(good.offsets(seed: 42, actorID: 1))
        XCTAssertEqual(values.count, 128)
        XCTAssertTrue(values.values.allSatisfy { (-100...100).contains($0) })
    }
}
