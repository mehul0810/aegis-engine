import AegisCore
import XCTest

final class AdaptiveResolutionReplacementTests: XCTestCase {
    func testGenericFailedReplacementKeepsTierUntilFreshDwellAndFeedback() throws {
        var policy = try XCTUnwrap(AdaptiveResolution(budgetMilliseconds: 16))
        let quality = SIMD2(2880, 1620), balanced = SIMD2(1920, 1080)
        func sample(_ time: Double, _ ms: Double? = 20, increase: Bool = true) -> SIMD2<Int>? {
            policy.input(width: 3840, height: 2160, spatialAvailable: true,
                         previousGPUTimeMS: ms, allowIncrease: increase, uptime: time)
        }
        for _ in 0..<4 { XCTAssertNil(sample(0)) }
        XCTAssertEqual(sample(0), quality)
        // The renderer rolls back its speculative policy before deferring.
        for _ in 0..<3 { XCTAssertEqual(sample(1), quality) }
        var candidate = policy
        XCTAssertEqual(candidate.input(width: 3840, height: 2160, spatialAvailable: true,
            previousGPUTimeMS: 20, uptime: 1), balanced)
        policy.deferReplacement(uptime: 1)
        for _ in 0..<20 { XCTAssertEqual(sample(5.999), quality) }
        XCTAssertEqual(sample(.nan), quality)
        // Missing feedback breaks the accumulated retry streak.
        XCTAssertEqual(sample(5.999, nil), quality)
        for _ in 0..<3 { XCTAssertEqual(sample(6), quality) }
        XCTAssertEqual(sample(6), balanced)
    }

    func testReplacementCooldownDoesNotPreventResetOrLegalNativeFallback() throws {
        var policy = try XCTUnwrap(AdaptiveResolution(budgetMilliseconds: 16))
        for _ in 0..<5 {
            _ = policy.input(width: 256, height: 256, spatialAvailable: true, previousGPUTimeMS: 20, uptime: 0)
        }
        policy.deferReplacement(uptime: 1)
        XCTAssertNil(policy.input(width: 256, height: 256, spatialAvailable: false, previousGPUTimeMS: 20, uptime: 2))
        XCTAssertNil(policy.input(width: 128, height: 128, spatialAvailable: true, previousGPUTimeMS: 20, uptime: 2))
        // New output resets the failed replacement's old-output backoff.
        for _ in 0..<3 {
            XCTAssertNil(policy.input(width: 128, height: 128, spatialAvailable: true, previousGPUTimeMS: 20, uptime: 2))
        }
        XCTAssertEqual(policy.input(width: 128, height: 128, spatialAvailable: true,
            previousGPUTimeMS: 20, uptime: 2), SIMD2(96, 96))
        policy.rejectScaler()
        XCTAssertNil(policy.input(width: 128, height: 128, spatialAvailable: true, previousGPUTimeMS: 20, uptime: 10))
    }
}
