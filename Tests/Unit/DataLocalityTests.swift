import AegisCore
import Foundation
import XCTest

/// AEGIS_MEASURE_LOCALITY=1 swift test -c release -j 2 --filter DataLocalityTests
/// Compare one position pass on actual record layouts. The scalar source may
/// autovectorize. Buffer strides approximate bytes traversed, not cache misses.
/// No production switch. Consider a follow-up only at >=10% lower all-in p95.
final class DataLocalityTests: XCTestCase {
    typealias Point = SIMD3<Float>

    func testPositionPasses() throws {
        guard ProcessInfo.processInfo.environment["AEGIS_MEASURE_LOCALITY"] == "1" else {
            throw XCTSkip("Opt-in position layout measurements")
        }
        let points = (0..<4096).map { Point(Float($0), Float($0 % 7), -Float($0)) }
        let entities = try points.map { point in
            let world = try XCTUnwrap(WorldPosition(meters: SIMD3<Double>(point)))
            let pose = try XCTUnwrap(SceneRenderPose(position: world, orientation: .identity))
            return EntitySimulation.State(pose: pose, cell: 1, activation: .active)
        }
        compare("entity", entities) { Point($0.pose.position.meters) }
        compare("transform", try points.map { try XCTUnwrap(Skeleton.Transform(translation: $0)) }) { $0.translation }
        compare("asset", points.map { SceneMesh.Vertex(position: $0, normal: [0, 1, 0]) }) { $0.position }
    }

    private func compare<Row>(_ label: String, _ rows: [Row], position: (Row) -> Point) {
        // Allocate once outside timing. Record the actual capacities of all
        // three owned arrays. This excludes allocator metadata and test code.
        var direct = [Point](repeating: .zero, count: rows.count)
        var packed = [Point](repeating: .zero, count: rows.count)
        var result = [Point](repeating: .zero, count: rows.count)
        let scratch = (direct.capacity + packed.capacity + result.capacity) * MemoryLayout<Point>.stride
        XCTAssertLessThanOrEqual(scratch, 256 * 1024)
        var baseline = [UInt64](), inclusive = [UInt64](), kernel = [UInt64]()
        func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        for pass in -8..<100 {
            let offset = Point(Float(pass), -5, 3)
            func scalar() {
                let start = now()
                for i in rows.indices {
                    let p = position(rows[i])
                    direct[i] = Point(p.x + offset.x, p.y + offset.y, p.z + offset.z)
                }
                let elapsed = now() - start
                if pass >= 0 { baseline.append(elapsed) }
            }
            func vector() {
                let start = now()
                for i in rows.indices { packed[i] = position(rows[i]) }
                let ready = now()
                for i in rows.indices { result[i] = packed[i] + offset }
                let end = now()
                if pass >= 0 {
                    inclusive.append(end - start)
                    kernel.append(end - ready)
                }
            }
            if pass.isMultiple(of: 2) { scalar(); vector() } else { vector(); scalar() }
            XCTAssertEqual(direct, result)
        }
        let sourceBytes = rows.count * MemoryLayout<Row>.stride
        for (mode, times) in [("scalar", baseline), ("includingPack", inclusive), ("packedOnly", kernel)] {
            let ns = times.sorted()
            XCTAssertLessThanOrEqual(ns[98], 10_000_000)
            print("Locality \(label) \(mode) sourceBytes=\(sourceBytes) scratchBytes=\(scratch) " +
                  "p95NS=\(ns[94]) p99NS=\(ns[98])")
        }
    }
}
