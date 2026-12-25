import AegisCore
import XCTest
import simd

final class HumanPerformanceTests: XCTestCase {
    func testTissueLagReleaseAndLoopBoundary() throws {
        func bake(_ values: [SIMD2<Float>]) -> [SIMD2<Float>]? {
            SoftTissueResponse.loop(activation: values, ticksPerSecond: 24, angularFrequency: 18)
        }
        var input = [SIMD2<Float>](repeating: .zero, count: 96)
        for i in 12..<32 { input[i].x = 1 }
        let output = try XCTUnwrap(bake(input))
        XCTAssertEqual(output.count, 96)
        XCTAssertTrue(output.allSatisfy { $0.y == 0 && (0...1).contains($0.x) })
        XCTAssertTrue(output[12].x > 0 && output[12].x < 0.5)
        XCTAssertGreaterThan(output[31].x, 0.99)
        XCTAssertGreaterThan(output[32].x, 0.5)
        XCTAssertLessThan(output[95].x, 1e-6)
        let shifted = try XCTUnwrap(bake(Array(input[24...] + input[..<24])))
        for i in output.indices {
            XCTAssertEqual(shifted[i].x, output[(i + 24) % 96].x, accuracy: 1e-5)
        }
        XCTAssertNil(bake(Array(input.prefix(8))))
        XCTAssertNil(bake(Array(repeating: .zero, count: 4097)))
        input[20].y = .nan
        XCTAssertNil(bake(input))
        input[20].y = 0
        XCTAssertEqual(bake(input), output)
    }

    func testFlexionIgnoresTwistAndRejectsInvalidLinks() throws {
        let link = SIMD3<Float>(1, 0, 0)
        let driver = try XCTUnwrap(LimbFlexion(proximal: link * 3, distal: link * 2))
        let full = simd_quatf(angle: .pi / 2, axis: [0,0,1]).vector
        XCTAssertEqual(driver.activation(relativeRotation: [0,0,0,1]), 0)
        XCTAssertEqual(driver.activation(relativeRotation: simd_quatf(angle: 1, axis: link).vector), 0)
        XCTAssertEqual(try XCTUnwrap(driver.activation(relativeRotation: full)), 1, accuracy: 1e-5)
        XCTAssertEqual(driver.activation(relativeRotation: full), driver.activation(relativeRotation: -full))
        XCTAssertNil(driver.activation(relativeRotation: [.nan,0,0,1]))
        XCTAssertNil(driver.activation(relativeRotation: .zero))
        XCTAssertNil(LimbFlexion(proximal: .zero, distal: link))
        XCTAssertNil(LimbFlexion(proximal: link, distal: -link))
        XCTAssertEqual(driver.activation(relativeRotation: [0,0,0,1]), 0)
    }

    func testSpeechInterruptionKeepsExpressionAndRestoresAtExactCursor() throws {
        let track = try XCTUnwrap(FacialPerformance(
            expressions: [.init(tick: 0, gaze: [0.5, 0], smile: 0.7),
                          .init(tick: 12, gaze: [0.5, 0], blink: 1, smile: 0.7)],
            visemes: [.init(tick: 0, articulation: .bilabial), .init(tick: 4, articulation: .openVowel),
                      .init(tick: 9, articulation: .roundedVowel), .init(tick: 12, articulation: .rest)],
            maximumKeys: 6))
        let rounded = try XCTUnwrap(track.sample(at: 9))
        XCTAssertGreaterThan(rounded.round, 0.9)
        XCTAssertGreaterThan(rounded.blink, 0)
        let closed = try XCTUnwrap(track.sample(audioFrame: 24000, sampleRate: 48000, ticksPerSecond: 24))
        XCTAssertEqual(closed.jaw, 0)
        XCTAssertEqual(closed.blink, 1)
        XCTAssertEqual(closed.smile, rounded.smile)
        XCTAssertEqual(rounded, track.sample(audioFrame: 18000, sampleRate: 48000, ticksPerSecond: 24))
        XCTAssertGreaterThan(try XCTUnwrap(track.sample(at: 4)).jaw, rounded.jaw)
    }

    func testDeflectionIsPinnedBoundedAndReproducibleAfterReset() throws {
        var guide = try XCTUnwrap(PinnedSurfaceGuide(length: 0.04, maximumDeflection: 0.01, angularFrequency: 20))
        let original = guide
        for tick in 0..<96 {
            XCTAssertTrue(guide.advance(lateral: tick < 48 ? 2 : -2, outward: -0.03, seconds: 1 / 24))
            let tip = guide.offset - SIMD3<Float>(0, guide.length, 0)
            XCTAssertEqual(simd_length(tip), guide.length, accuracy: 1e-6)
            XCTAssertEqual(guide.offset.z, 0)
            XCTAssertLessThanOrEqual(abs(guide.offset.x), 0.010001)
        }
        XCTAssertLessThan(guide.offset.x, -0.009)
        guide.reset()
        XCTAssertEqual(guide.offset, .zero)
        var reference = original
        for invalid in [Float.nan, -Float.infinity, Float(11)] {
            XCTAssertFalse(guide.advance(lateral: invalid, outward: 1, seconds: 1 / 24))
            XCTAssertFalse(guide.advance(lateral: 1, outward: invalid, seconds: 1 / 24))
            XCTAssertFalse(guide.advance(lateral: 1, outward: 1, seconds: invalid))
        }
        for _ in 0..<96 {
            XCTAssertTrue(guide.advance(lateral: 0.005, outward: 0.008, seconds: 1 / 24))
            XCTAssertTrue(reference.advance(lateral: 0.005, outward: 0.008, seconds: 1 / 24))
            XCTAssertEqual(reference.offset, guide.offset)
        }
        XCTAssertGreaterThan(guide.offset.z, 0.007)
        XCTAssertNil(PinnedSurfaceGuide(length: 0, maximumDeflection: 0.01, angularFrequency: 20))
        XCTAssertNil(PinnedSurfaceGuide(length: 0.04, maximumDeflection: 0.04, angularFrequency: 20))
        XCTAssertNil(PinnedSurfaceGuide(length: 0.04, maximumDeflection: 0.01, angularFrequency: .nan))
    }
}
