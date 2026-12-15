import AegisCore
import Darwin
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
        try compare("entity", entities) { Point($0.pose.position.meters) }
        try compare("transform", try points.map { try XCTUnwrap(Skeleton.Transform(translation: $0)) }) { $0.translation }
        try compare("asset", points.map { SceneMesh.Vertex(position: $0, normal: [0, 1, 0]) }) { $0.position }
    }

    // Only the three position buffers are measured. Never query malloc_size
    // on an Array's element storage, which may point inside an allocation.
    private final class Scratch {
        let points: UnsafeMutableBufferPointer<Point>
        let allocatedBytes: Int

        init?(count: Int, budget: Int) {
            guard (1...4096).contains(count) else { return nil }
            let requested = count * MemoryLayout<Point>.stride
            guard requested <= budget, let raw = malloc(requested) else { return nil }
            let actual = malloc_size(raw)
            guard actual >= requested, actual <= budget else {
                free(raw)
                return nil
            }
            allocatedBytes = actual
            points = UnsafeMutableBufferPointer(start: raw.bindMemory(to: Point.self, capacity: count), count: count)
            points.initialize(repeating: .zero)
        }

        deinit {
            points.deinitialize()
            free(points.baseAddress)
        }
    }

    func testScratchRejectsOverBudgetAndRecovers() throws {
        XCTAssertNil(Scratch(count: 4096, budget: 4096 * MemoryLayout<Point>.stride - 1))
        XCTAssertNil(Scratch(count: .max, budget: .max))
        let recovered = try XCTUnwrap(Scratch(count: 4096, budget: 256 * 1024))
        XCTAssertEqual(recovered.points[4095], .zero)
    }

    private func compare<Row>(_ label: String, _ rows: [Row], position: (Row) -> Point) throws {
        var buffers: [Scratch] = []
        var scratch = 0
        for _ in 0..<3 {
            let buffer = try XCTUnwrap(Scratch(count: rows.count, budget: 256 * 1024 - scratch))
            scratch += buffer.allocatedBytes
            buffers.append(buffer)
        }
        defer { withExtendedLifetime(buffers) {} }
        let direct = buffers[0].points
        let packed = buffers[1].points
        let result = buffers[2].points
        XCTAssertLessThanOrEqual(scratch, 256 * 1024)
        print("Locality \(label) scratchAllocations=\(buffers.count) scalarBytes=\(buffers[0].allocatedBytes) " +
              "simdBytes=\(buffers[1].allocatedBytes + buffers[2].allocatedBytes)")
        var baseline = [UInt64](), inclusive = [UInt64](), kernel = [UInt64]()
        baseline.reserveCapacity(100)
        inclusive.reserveCapacity(100)
        kernel.reserveCapacity(100)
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
            XCTAssertTrue(direct.elementsEqual(result))
        }
        let sourceBytes = rows.count * MemoryLayout<Row>.stride
        for (mode, times) in [("scalar", baseline), ("includingPack", inclusive), ("packedOnly", kernel)] {
            let ns = times.sorted()
            XCTAssertLessThanOrEqual(ns[98], 10_000_000)
            print("Locality \(label) \(mode) sourceStrideBytesProxy=\(sourceBytes) scratchBytes=\(scratch) " +
                  "p95NS=\(ns[94]) p99NS=\(ns[98])")
        }
    }
}
