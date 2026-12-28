import AegisCore
import XCTest

final class AdaptiveResolutionTests: XCTestCase {
    func testThreeQuarterFloorSurvivesPressureAndResize() throws {
        var policy = try XCTUnwrap(AdaptiveResolution(budgetMilliseconds: 16, minimumScale: .threeQuarters))
        func sample(_ width: Int = 3840, ms: Double = 20, increase: Bool = true) -> SIMD2<Int>? {
            policy.input(width: width, height: 2160, spatialAvailable: true,
                         previousGPUTimeMS: ms, allowIncrease: increase)
        }
        let floor = SIMD2(2880, 1620)
        for _ in 0..<4 { XCTAssertNil(sample()) }
        for _ in 0..<64 { XCTAssertEqual(sample(), floor) }
        for _ in 0..<30 { XCTAssertEqual(sample(ms: 2, increase: false), floor) }
        for _ in 0..<29 { XCTAssertEqual(sample(ms: 2), floor) }
        XCTAssertNil(sample(ms: 2))
        // Half size is legal for this width, but below the selected floor.
        for _ in 0..<12 { XCTAssertNil(sample(3838)) }
        for _ in 0..<4 { XCTAssertNil(sample()) }
        XCTAssertEqual(sample(), floor)
        policy.rejectScaler()
        for _ in 0..<8 { XCTAssertNil(sample()) }
        policy.reset()
        for _ in 0..<4 { XCTAssertNil(sample()) }
        XCTAssertEqual(sample(), floor)
    }

    func testFeedback() {
        var policy = AdaptiveResolution(budgetMilliseconds: 33)!
        func frame(_ time: Double?, _ increase: Bool = true) -> SIMD2<Int>? {
            policy.input(width: 3840, height: 2160, spatialAvailable: true,
                         previousGPUTimeMS: time, allowIncrease: increase)
        }
        for _ in 0..<4 { XCTAssertNil(frame(40)) }
        XCTAssertNil(frame(.nan))
        for _ in 0..<3 { XCTAssertNil(frame(40)) }
        for _ in 0..<4 { XCTAssertEqual(frame(40), SIMD2(2880, 1620)) }
        for _ in 0..<60 { XCTAssertEqual(frame(40), SIMD2(1920, 1080)) }
        for _ in 0..<40 { XCTAssertEqual(frame(14), SIMD2(1920, 1080)) }
        for _ in 0..<40 { XCTAssertEqual(frame(5, false), SIMD2(1920, 1080)) }
        for _ in 0..<29 { XCTAssertEqual(frame(5), SIMD2(1920, 1080)) }
        for _ in 0..<30 { XCTAssertEqual(frame(5), SIMD2(2880, 1620)) }
        XCTAssertNil(frame(5))
    }

    func testConstraintsAndFailure() {
        XCTAssertNil(AdaptiveResolution(budgetMilliseconds: .infinity))
        XCTAssertNil(AdaptiveResolution(budgetMilliseconds: 0))
        var policy = AdaptiveResolution(budgetMilliseconds: 33)!
        func repeatLoad(_ w: Int, _ h: Int, available: Bool = true) -> SIMD2<Int>? {
            var last: SIMD2<Int>?
            for _ in 0..<5 {
                last = policy.input(width: w, height: h, spatialAvailable: available, previousGPUTimeMS: 50)
            }
            return last
        }
        XCTAssertNil(repeatLoad(.max, -1))
        XCTAssertNil(repeatLoad(4096, 4096))
        XCTAssertNil(repeatLoad(1001, 600))
        XCTAssertNil(repeatLoad(1002, 600, available: false))
        XCTAssertEqual(repeatLoad(1002, 600), SIMD2(501, 300))
        policy.rejectScaler()
        XCTAssertNil(repeatLoad(1002, 600))
        XCTAssertNil(policy.input(width: 1024, height: 576, spatialAvailable: true, previousGPUTimeMS: 50))
        XCTAssertEqual(repeatLoad(1024, 576), SIMD2(768, 432))
        XCTAssertNil(repeatLoad(1024, 576, available: false))
    }
}

extension AdaptiveResolutionTests {
    func testReconstructedClockRegressionBreaksBothStreaks() throws {
        var policy = try XCTUnwrap(AdaptiveResolution(budgetMilliseconds: 16,
            profile: .reconstructed4K(initial: .quality)))
        func sample(_ time: Double, _ ms: Double, enabled: Bool = true) -> SIMD2<Int>? {
            policy.input(width: 3840, height: 2160, spatialAvailable: enabled,
                         previousGPUTimeMS: ms, uptime: time)
        }
        let high = AdaptiveResolution.Tier.quality.size, low = AdaptiveResolution.Tier.balanced.size
        XCTAssertEqual(sample(0, 20), high)
        for _ in 0..<3 { XCTAssertEqual(sample(10, 20), high) }
        XCTAssertEqual(sample(9, 20), high)
        for _ in 0..<3 { XCTAssertEqual(sample(10, 20), high) }
        XCTAssertEqual(sample(10, 20), low)
        for _ in 0..<29 { XCTAssertEqual(sample(20, 1), low) }
        XCTAssertEqual(sample(19, 1), low)
        policy.deferReplacement(uptime: 19)
        for _ in 0..<30 { XCTAssertEqual(sample(24, 1), low) }
        XCTAssertEqual(sample(25, 1), high)
        XCTAssertNil(sample(26, 20, enabled: false))
        XCTAssertNil(sample(25, 20))
        XCTAssertEqual(sample(26, 20), high)
        policy.reset()
        XCTAssertEqual(sample(0, 20), high)
    }

    func testReconstructedDwellPressureAndCut() throws {
        var policy = try XCTUnwrap(AdaptiveResolution(budgetMilliseconds: 20,
            profile: .reconstructed4K(initial: .quality)))
        let quality = SIMD2(2560, 1440), balanced = SIMD2(1920, 1080)
        func sample(_ time: Double, _ ms: Double? = 21, increase: Bool = true) -> SIMD2<Int>? {
            policy.input(width: 3840, height: 2160, spatialAvailable: true,
                         previousGPUTimeMS: ms, allowIncrease: increase, uptime: time)
        }
        XCTAssertEqual(sample(0), quality)
        for _ in 0..<10 { XCTAssertEqual(sample(4.999), quality) }
        XCTAssertEqual(sample(5), balanced)
        for _ in 0..<40 { XCTAssertEqual(sample(9.999, 8), balanced) }
        XCTAssertEqual(sample(10, 8, increase: false), balanced)
        for _ in 0..<29 { XCTAssertEqual(sample(10, 8), balanced) }
        XCTAssertEqual(sample(10, nil), balanced)
        for _ in 0..<29 { XCTAssertEqual(sample(10, 8), balanced) }
        XCTAssertEqual(sample(10, 8), quality)
        for _ in 0..<3 { XCTAssertEqual(sample(15), quality) }
        XCTAssertEqual(sample(15, .nan), quality)
        for _ in 0..<3 { XCTAssertEqual(sample(15), quality) }
        XCTAssertEqual(sample(15), balanced)
    }

    func testRejectedReplacementRestartsDwellAndStreakWithoutSpendingASwitch() throws {
        var policy = try XCTUnwrap(AdaptiveResolution(budgetMilliseconds: 16,
            profile: .reconstructed4K(initial: .balanced)))
        func sample(_ time: Double, _ ms: Double = 1) -> SIMD2<Int>? {
            policy.input(width: 3840, height: 2160, spatialAvailable: true, previousGPUTimeMS: ms, uptime: time)
        }
        let balanced = AdaptiveResolution.Tier.balanced.size, quality = AdaptiveResolution.Tier.quality.size
        XCTAssertEqual(sample(0), balanced)
        for _ in 0..<29 { XCTAssertEqual(sample(5), balanced) }
        policy.deferReplacement(uptime: 5)
        XCTAssertEqual(sample(10), balanced)
        for _ in 0..<28 { XCTAssertEqual(sample(10), balanced) }
        policy.deferReplacement(uptime: 10)
        for _ in 0..<30 { XCTAssertEqual(sample(14.999), balanced) }
        XCTAssertEqual(sample(15), quality)
        for index in 2...37 {
            let reducing = index.isMultiple(of: 2)
            var value: SIMD2<Int>?
            for _ in 0..<30 { value = sample(Double(10 + index * 5), reducing ? 20 : 1) }
            XCTAssertEqual(value, reducing || index == 37 ? balanced : quality)
        }
    }

    func testReenablingScalingRequiresFreshDwellAndTimingBeforeRestoration() throws {
        var policy = try XCTUnwrap(AdaptiveResolution(budgetMilliseconds: 16,
            profile: .reconstructed4K(initial: .quality)))
        func sample(_ time: Double, _ ms: Double, enabled: Bool = true, increase: Bool = true) -> SIMD2<Int>? {
            policy.input(width: 3840, height: 2160, spatialAvailable: enabled,
                         previousGPUTimeMS: ms, allowIncrease: increase, uptime: time)
        }
        let quality = AdaptiveResolution.Tier.quality.size, balanced = AdaptiveResolution.Tier.balanced.size
        XCTAssertEqual(sample(0, 20), quality)
        for _ in 0..<3 { XCTAssertEqual(sample(5, 20), quality) }
        XCTAssertEqual(sample(5, 20), balanced)
        for _ in 0..<29 { XCTAssertEqual(sample(10, 1), balanced) }
        for _ in 0..<2 { XCTAssertNil(sample(11, 1, enabled: false)) }
        XCTAssertEqual(sample(12, 1, increase: false), balanced)
        for _ in 0..<30 { XCTAssertEqual(sample(16.99, 1), balanced) }
        XCTAssertEqual(sample(17, 1), quality)
        policy.reset()
        XCTAssertEqual(sample(18, 1), quality)
    }

    func testReconstructedCapAndFallback() throws {
        var policy = try XCTUnwrap(AdaptiveResolution(budgetMilliseconds: 16,
            profile: .reconstructed4K(initial: .balanced)))
        let quality = SIMD2(2560, 1440), balanced = SIMD2(1920, 1080)
        func sample(_ t: Double, _ ms: Double, width: Int = 3840, enabled: Bool = true) -> SIMD2<Int>? {
            policy.input(width: width, height: 2160, spatialAvailable: enabled,
                         previousGPUTimeMS: ms, uptime: t)
        }
        XCTAssertNil(sample(.nan, 1))
        XCTAssertNil(sample(0, 1, width: 3838))
        XCTAssertNil(sample(0, 1, enabled: false))
        XCTAssertEqual(sample(0, 1), balanced)
        for i in 1...37 {
            let drop = i.isMultiple(of: 2)
            var result: SIMD2<Int>?
            for _ in 0..<30 { result = sample(Double(i * 5), drop ? 30 : 1) }
            XCTAssertEqual(result, drop || i == 37 ? balanced : quality)
        }
        XCTAssertNil(sample(190, 1, enabled: false))
        XCTAssertEqual(sample(191, 1), balanced)
        for _ in 0..<30 { XCTAssertEqual(sample(196, 1), balanced) }
        policy.rejectScaler()
        XCTAssertNil(sample(200, 1))
        policy.reset()
        XCTAssertEqual(sample(201, 1), balanced)
    }
}
