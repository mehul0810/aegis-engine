import AegisCore
import XCTest

final class AdaptiveRenderingPolicyTests: XCTestCase {
    private func environment(spatial: Bool = true, temporal: Bool = true) -> TechniqueCatalog.Environment {
        .init(engineRevision: "engine", workloadID: "scene", hardwareScopeID: "scope",
              apiAvailability: ["metalfx.spatial.api": .available, "metalfx.temporal.api": .available],
              deviceAvailability: .available,
              deviceSupport: ["metalfx.spatial": spatial ? .supported : .unsupported,
                              "metalfx.temporal": temporal ? .supported : .unsupported],
              commandQueueAvailability: .unknown, resourceAvailability: [:])
    }

    func testHeadroomAndMonotonicTime() throws {
        var policy = try XCTUnwrap(AdaptiveRenderingPolicy(environment: environment(),
            available: [.spatial], targetFPS: 30, allowSpatialTrial: true))
        XCTAssertEqual(policy.budgetMilliseconds, 1000.0 / 30 * 0.85, accuracy: 0.001)
        XCTAssertNil(AdaptiveRenderingPolicy(environment: environment(), available: [.native],
            targetFPS: 30, gpuBudgetFraction: .nan))
        var d = try XCTUnwrap(policy.select(width: 3840, height: 2160, feedback: nil, atUptime: 10))
        XCTAssertNil(policy.select(width: 3840, height: 2160,
            feedback: .init(generation: d.generation, gpuMilliseconds: 100), atUptime: 9))
        for i in 1...4 {
            d = try XCTUnwrap(policy.select(width: 3840, height: 2160,
                feedback: .init(generation: d.generation, gpuMilliseconds: 32), atUptime: 10 + Double(i)))
        }
        XCTAssertEqual(d.route, .spatial)
    }

    func testFailureRefusalSelectsNativeAtCurrentTimestamp() throws {
        var p = try XCTUnwrap(AdaptiveRenderingPolicy(environment: environment(), available: [.spatial],
            targetFPS: 30, allowSpatialTrial: true))
        var d = try XCTUnwrap(p.select(width: 3840, height: 2160, feedback: nil, atUptime: 1))
        for i in 2...5 {
            d = try XCTUnwrap(p.select(width: 3840, height: 2160,
                feedback: .init(generation: d.generation, gpuMilliseconds: 40), atUptime: Double(i)))
        }
        XCTAssertEqual(d.route, .spatial)
        // A failed completed command produces no timing. Reject before
        // selecting, using the caller's one timestamp for the new frame.
        p.rejectReconstruction()
        d = try XCTUnwrap(p.select(width: 3840, height: 2160, feedback: nil, atUptime: 6))
        XCTAssertEqual(d.route, .native)
        XCTAssertEqual(d.internalSize, d.output)
        XCTAssertNotNil(p.select(width: 3840, height: 2160, feedback: nil, atUptime: 7))
    }

    func testNativeStartTwoThirdsFloorCooldownAndRecovery() throws {
        var policy = try XCTUnwrap(AdaptiveRenderingPolicy(environment: environment(),
            available: [.native, .spatial], targetFPS: 30, allowSpatialTrial: true))
        var d = try XCTUnwrap(policy.select(width: 3840, height: 2160, feedback: nil, atUptime: 0))
        XCTAssertEqual(d.route, .native)
        func step(_ ms: Double?, _ time: Double, bottleneck: OptionalWorkOrchestrator.Coordinator.Bottleneck? = nil,
                  pressure: Bool = false, recover: Bool = true, token: UInt64? = nil) throws {
            d = try XCTUnwrap(policy.select(width: 3840, height: 2160,
                feedback: .init(generation: token ?? d.generation, gpuMilliseconds: ms, bottleneck: bottleneck),
                underPressure: pressure, allowRecovery: recover, atUptime: time))
        }
        for i in 1...3 { try step(40, Double(i) / 10); XCTAssertEqual(d.route, .native) }
        try step(40, 0.4)
        XCTAssertEqual(d.route, .spatial); XCTAssertEqual(d.internalSize, SIMD2(2560,1440))
        for i in 1...30 { try step(40, 0.4 + Double(i) / 20) }
        XCTAssertEqual(d.internalSize, SIMD2(2560,1440), "No second transition inside dwell")
        try step(40, 5.5); XCTAssertEqual(d.internalSize, SIMD2(1920,1080))
        for i in 1...4 { try step(40, 5.5 + Double(i) / 10) }
        XCTAssertEqual(d.detail, .balanced)
        try step(nil, 6, pressure: true); XCTAssertEqual(d.detail, .constrained)
        for i in 1...60 { try step(2, 6 + Double(i) / 10) }
        XCTAssertEqual(d.detail, .full)
        let fullGeneration = d.generation
        for i in 1...29 { try step(2, 12 + Double(i) / 10) }
        XCTAssertEqual(d.internalSize, SIMD2(1920,1080))
        XCTAssertEqual(d.generation, fullGeneration)
        try step(2, 15)
        XCTAssertNotEqual(d.generation, fullGeneration)
        XCTAssertEqual(d.internalSize, SIMD2(2560,1440))
        for i in 1...60 { try step(2, 15 + Double(i) / 10) }
        XCTAssertEqual(d.route, .native)
    }

    func testNoUnsupportedOrUnqualifiedReconstructionAndNonGPUBottleneck() throws {
        for (env, trial) in [(environment(spatial: false), true), (environment(), false)] {
            var p = try XCTUnwrap(AdaptiveRenderingPolicy(environment: env, available: [.spatial, .temporal],
                                                           targetFPS: 30, allowSpatialTrial: trial))
            var d = try XCTUnwrap(p.select(width: 3840, height: 2160, feedback: nil, atUptime: 0))
            for i in 1...10 {
                d = try XCTUnwrap(p.select(width: 3840, height: 2160,
                        feedback: .init(generation: d.generation, gpuMilliseconds: 100), atUptime: Double(i)))
            }
            XCTAssertEqual(d.route, .native)
        }
        var p = try XCTUnwrap(AdaptiveRenderingPolicy(environment: environment(), available: [.spatial],
                                                       targetFPS: 30, allowSpatialTrial: true))
        var d = try XCTUnwrap(p.select(width: 3840, height: 2160, feedback: nil, atUptime: 0))
        for i in 1...10 {
            d = try XCTUnwrap(p.select(width: 3840, height: 2160,
                feedback: .init(generation: d.generation, gpuMilliseconds: 100, bottleneck: .cpu), atUptime: Double(i)))
        }
        XCTAssertEqual(d.route, .native); XCTAssertEqual(d.detail, .full)
    }

    func testStaleFeedbackResizeScalerRefusalAndQualifiedTemporalOnly() throws {
        var p = try XCTUnwrap(AdaptiveRenderingPolicy(environment: environment(), available: [.spatial],
                                                       targetFPS: 30, allowSpatialTrial: true))
        var d = try XCTUnwrap(p.select(width: 3840, height: 2160, feedback: nil, atUptime: 0))
        let stale = d.generation
        for i in 1...4 {
            d = try XCTUnwrap(p.select(width: 3840, height: 2160,
                feedback: .init(generation: d.generation, gpuMilliseconds: 50), atUptime: Double(i)))
        }
        XCTAssertEqual(d.internalSize, SIMD2(2560,1440))
        for i in 5...20 {
            d = try XCTUnwrap(p.select(width: 3840, height: 2160,
                feedback: .init(generation: stale, gpuMilliseconds: 500), atUptime: Double(i)))
        }
        XCTAssertEqual(d.internalSize, SIMD2(2560,1440))
        p.rejectReconstruction(underPressure: true)
        d = try XCTUnwrap(p.select(width: 3840, height: 2160, feedback: nil, atUptime: 21))
        XCTAssertEqual(d.route, .native); XCTAssertEqual(d.detail, .constrained)
        d = try XCTUnwrap(p.select(width: 1920, height: 1080,
            feedback: .init(generation: stale, gpuMilliseconds: 500), atUptime: 22))
        XCTAssertEqual(d.route, .native); XCTAssertEqual(d.detail, .full)
        XCTAssertNil(p.select(width: .max, height: .max, feedback: nil, atUptime: 22))
        let evidence = try XCTUnwrap(TechniqueCatalog.Measurement(engineRevision: "engine", workloadID: "scene",
            hardwareScopeID: "scope", cost: 1, benefit: 5))
        let qualified = try XCTUnwrap(AdaptiveRenderingPolicy(environment: environment(), available: [.temporal],
            targetFPS: 60, measurements: [.temporal: evidence]))
        XCTAssertEqual(qualified.reconstructionRoute, .temporal)
        let notReady = try XCTUnwrap(AdaptiveRenderingPolicy(environment: environment(), available: [],
            targetFPS: 60, measurements: [.temporal: evidence]))
        XCTAssertEqual(notReady.reconstructionRoute, .native)
    }

    func testCurrentOwnerPressureAndTelemetryApplyWithoutPredecessor() throws {
        var policy = try XCTUnwrap(AdaptiveRenderingPolicy(environment: environment(),
            available: [.spatial], targetFPS: 30, allowSpatialTrial: true))
        var d = try XCTUnwrap(policy.select(width: 3840, height: 2160, feedback: nil,
            currentBottleneck: .memory, atUptime: 0))
        XCTAssertEqual(d.detail, .constrained)
        for i in 1...40 {
            d = try XCTUnwrap(policy.select(width: 3840, height: 2160,
                feedback: .init(generation: d.generation, gpuMilliseconds: 1),
                currentBottleneck: .telemetryUnavailable, atUptime: Double(i)))
        }
        XCTAssertEqual(d.detail, .constrained)
        d = try XCTUnwrap(policy.select(width: 1920, height: 1080,
            feedback: nil, currentBottleneck: .thermal, atUptime: 41))
        XCTAssertEqual(d.detail, .constrained)
        XCTAssertEqual(d.route, .native)
    }
}
