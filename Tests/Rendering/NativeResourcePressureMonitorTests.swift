import AegisCore
@testable import AegisPlatform
import Dispatch
import Metal
import XCTest

final class NativeResourcePressureMonitorTests: XCTestCase, @unchecked Sendable {
    private typealias Policy = ResourcePressurePolicy
    private typealias Monitor = NativeResourcePressureMonitor

    private func ledger(_ size: Int = 400) throws -> ResourceResidencyBudget {
        ResourceResidencyBudget(limits: try XCTUnwrap(.init(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: size,
            maximumResidentEstimatedBytes: size, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: size, maximumTotalLogicalBytes: size, maximumLiveLeaseCount: 4)))
    }

    private func configuration(_ budget: ResourceResidencyBudget, observe: Bool = true) throws -> Policy.Configuration {
        try XCTUnwrap(.init(budgetLimits: budget.limits,
                            engineEstimateThresholds: XCTUnwrap(.init(lowWaterBytes: 200, warningBytes: 300,
                                                                     criticalBytes: 400)),
                            maximumOptionalAdmissionEstimatedBytes: 100, maximumResidencyReductionEstimatedBytes: 100,
                            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 10,
                            observesSystemPressure: observe))
    }

    private func replay(_ budget: ResourceResidencyBudget) throws -> Monitor {
        Monitor(budget: budget, policy: Policy(configuration: try configuration(budget)), source: nil)
    }

    private func measured(_ budget: ResourceResidencyBudget, observe: Bool = false) throws -> Policy.Configuration {
        let thresholds = try XCTUnwrap(Policy.ByteThresholds(lowWaterBytes: 100, warningBytes: 200,
                                                              criticalBytes: 300))
        return try XCTUnwrap(.init(budgetLimits: budget.limits, engineEstimateThresholds: thresholds,
                                   maximumOptionalAdmissionEstimatedBytes: 100,
                                   maximumResidencyReductionEstimatedBytes: 100,
                                   minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 10,
                                   processFootprintThresholds: thresholds, metalAllocationThresholds: thresholds,
                                   observesSystemPressure: observe))
    }

    func testFailedReadingClearsOnlyCurrentValueAndRestartsRecovery() throws {
        let budget = try ledger()
        let policy = Policy(configuration: try measured(budget))
        let readings = LockedReadings()
        let monitor = Monitor(budget: budget, policy: policy, source: nil) { readings.next() }
        let peak = try XCTUnwrap(monitor.observe(at: 0))
        XCTAssertEqual(peak.decision.sampledAtMonotonicNanoseconds, peak.monotonicTimeNanoseconds)
        XCTAssertEqual(peak.decision.activeSignals, [.metalAllocation, .processFootprint])
        XCTAssertEqual(peak.decision.priority, .critical)
        XCTAssertEqual(monitor.sample(at: 5)?.recoverySamples, 1)
        let missing = try XCTUnwrap(monitor.observe(at: 10))
        XCTAssertEqual(missing.decision.sampledAtMonotonicNanoseconds, missing.monotonicTimeNanoseconds)
        XCTAssertNil(missing.residency.processPhysicalFootprintBytes)
        XCTAssertEqual(missing.residency.peakProcessPhysicalFootprintBytes, 300)
        XCTAssertEqual(missing.residency.metalDeviceAllocationBytes, 90)
        XCTAssertEqual(missing.decision.missingSignals, .processFootprint)
        XCTAssertEqual(missing.decision.recoverySamples, 0)
        XCTAssertEqual(monitor.sample(at: 11)?.status, .recoveryPending)
        XCTAssertEqual(monitor.sample(at: 12)?.status, .withinBudget)
        XCTAssertEqual(peak.residency.processPhysicalFootprintBytes, 300)
        XCTAssertEqual(budget.snapshot.peakMetalDeviceAllocationBytes, 200)
        monitor.stop()
        XCTAssertNil(monitor.observe())
    }

    private final class LockedReadings: @unchecked Sendable {
        private let lock = NSLock()
        private var index = 0
        func next() -> (UInt64?, UInt64?) {
            lock.withLock {
                defer { index += 1 }
                switch index {
                case 0: return (300, 200)
                case 2: return (nil, 90)
                default: return (100, 100)
                }
            }
        }
    }

    func testTransientCriticalDeliveryCannotRecoverThroughMissingFootprint() throws {
        let budget = try ledger()
        let readings = LockedReadings()
        let monitor = Monitor(budget: budget, policy: Policy(configuration: try measured(budget, observe: true)),
                              source: nil) { readings.next() }
        monitor.record(.normal)
        XCTAssertEqual(monitor.sample(at: 0)?.priority, .critical)
        XCTAssertEqual(monitor.sample(at: 5)?.recoverySamples, 1)
        monitor.record(.critical)
        monitor.record(.normal)
        let gap = try XCTUnwrap(monitor.observe(at: 10))
        XCTAssertEqual(gap.decision.activeSignals, .systemPressure)
        XCTAssertEqual(gap.decision.missingSignals, .processFootprint)
        XCTAssertEqual(gap.decision.optionalAdmission, .deferAdmission(.criticalPressure))
        XCTAssertEqual(gap.decision.recoverySamples, 0)
        XCTAssertEqual(monitor.sample(at: 11)?.status, .recoveryPending)
        XCTAssertEqual(monitor.sample(at: 11)?.recoverySamples, 1)
        XCTAssertEqual(monitor.sample(at: 12)?.optionalAdmission, .allow(upToEstimatedBytes: 100))
        monitor.stop()
        XCTAssertNil(monitor.observe())
    }

    func testDeviceSamplingUsesRealCountersAndHonorsExplicitSignalSelection() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let budget = try ledger()
        let config = try measured(budget)
        XCTAssertNil(Monitor(budget: try ledger(600), configuration: config, device: device))
        XCTAssertNil(Monitor(budget: budget, configuration: try configuration(budget), device: device))
        let monitor = try XCTUnwrap(Monitor(budget: budget, configuration: config, device: device))
        let sample = try XCTUnwrap(monitor.observe())
        XCTAssertEqual(sample.residency, budget.snapshot)
        XCTAssertGreaterThan(try XCTUnwrap(sample.residency.processPhysicalFootprintBytes), 0)
        XCTAssertNotNil(sample.residency.metalDeviceAllocationBytes)
        XCTAssertTrue(sample.decision.activeSignals.contains(.processFootprint))
        XCTAssertTrue(sample.decision.missingSignals.isEmpty)
        let strict = Monitor(budget: budget, policy: Policy(configuration: try measured(budget, observe: true)),
                             source: nil) { (0, 0) }
        XCTAssertEqual(strict.sample()?.missingSignals, .systemPressure)
        strict.record(.critical)
        XCTAssertEqual(strict.sample()?.activeSignals, .systemPressure)
    }

    func testRealSourceRegistersAndCancelsWithoutRetainingOwner() throws {
        let budget = try ledger()
        let config = try configuration(budget)
        XCTAssertNil(Monitor(budget: try ledger(500), configuration: config))
        XCTAssertNil(Monitor(budget: budget, configuration: try configuration(budget, observe: false)))
        let live = try XCTUnwrap(Monitor(budget: budget, configuration: config))
        XCTAssertNotNil(live.sample())
        live.stop()
        live.stop()
        XCTAssertNil(live.sample())

        let registered = expectation(description: "macOS registered source")
        let cancelled = expectation(description: "macOS cancelled source")
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                              queue: .global(qos: .utility))
        source.setRegistrationHandler { registered.fulfill() }
        source.setCancelHandler { cancelled.fulfill() }
        var monitor: Monitor? = Monitor(budget: budget, policy: .init(configuration: config), source: source)
        let owner = { [weak monitor] in monitor }
        wait(for: [registered], timeout: 3)
        monitor = nil
        wait(for: [cancelled], timeout: 3)
        XCTAssertNil(owner())
    }

    func testDeliveredPressureIsDistinctFromRepeatedSamplesAndCoalescedPeaks() throws {
        let monitor = try replay(ledger())
        monitor.record([])
        let initial = try XCTUnwrap(monitor.observe(at: 0))
        XCTAssertNil(initial.sampledSystemPressure)
        XCTAssertNil(initial.latestSystemPressure)
        XCTAssertEqual(initial.deliveries.normal, 0)
        XCTAssertEqual(initial.deliveries.warning, 0)
        XCTAssertEqual(initial.deliveries.critical, 0)

        monitor.record([.warning, .critical])
        monitor.record(.warning)
        monitor.record(.normal)
        let peak = try XCTUnwrap(monitor.observe(at: 1))
        XCTAssertEqual(peak.sampledSystemPressure, .critical)
        XCTAssertEqual(peak.latestSystemPressure, .normal)
        XCTAssertEqual(peak.deliveries.normal, 1)
        XCTAssertEqual(peak.deliveries.warning, 1)
        XCTAssertEqual(peak.deliveries.critical, 1)
        for time in 2...33 {
            let repeated = try XCTUnwrap(monitor.observe(at: UInt64(time)))
            XCTAssertEqual(repeated.deliveries, peak.deliveries)
            XCTAssertEqual(repeated.sampledSystemPressure, .normal)
            XCTAssertEqual(repeated.latestSystemPressure, .normal)
        }
        monitor.record(.warning)
        let warning = try XCTUnwrap(monitor.observe(at: 34))
        XCTAssertEqual(warning.deliveries.warning, 2)
        XCTAssertEqual(warning.sampledSystemPressure, .warning)
        XCTAssertEqual(warning.deliveries.critical, 1)
        monitor.stop()
        monitor.record(.critical)
        XCTAssertNil(monitor.observe())
    }

    func testUnknownStartPeakBetweenSamplesAndStickyWarning() throws {
        let monitor = try replay(ledger())
        monitor.record([])
        XCTAssertEqual(monitor.sample(at: 0)?.optionalAdmission, .deferAdmission(.telemetryUnavailable))
        monitor.record([.warning, .critical])
        monitor.record(.warning)
        XCTAssertEqual(monitor.sample(at: 1)?.observedPriority, .critical)
        XCTAssertEqual(monitor.sample(at: 2)?.observedPriority, .warning)
        XCTAssertEqual(monitor.sample(at: 3)?.observedPriority, .warning)
        monitor.record(.normal)
        XCTAssertEqual(monitor.sample(at: 4)?.status, .recoveryPending)
        XCTAssertEqual(monitor.sample(at: 11)?.status, .withinBudget)
        monitor.stop()
        monitor.record(.critical)
        XCTAssertNil(monitor.sample(at: 12))
    }

    func testNormalSignalCannotOverrideLedgerPressure() throws {
        let budget = try ledger()
        let monitor = try replay(budget)
        monitor.record(.normal)
        let charge = try XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: 300, estimatedByteCount: 300))
        let lease = try budget.admit(charge, to: .resident)
        let decision = try XCTUnwrap(monitor.sample(at: 0))
        XCTAssertEqual(decision.activeSignals, .engineEstimate)
        XCTAssertEqual(decision.optionalAdmission, .deferAdmission(.warningPressure))
        XCTAssertEqual(decision.residencyReduction, .request(upToEstimatedBytes: 100))
        XCTAssertTrue(budget.release(lease))
        XCTAssertEqual(monitor.sample(at: 5)?.status, .recoveryPending)
        XCTAssertEqual(monitor.sample(at: 10)?.status, .withinBudget)
    }

    func testConcurrentDeliverySamplingAndStopCannotRestartMonitor() throws {
        let monitor = try replay(ledger())
        DispatchQueue.concurrentPerform(iterations: 256) { index in
            monitor.record(index == 64 ? .critical : .normal)
        }
        XCTAssertEqual(monitor.sample()?.observedPriority, .critical)
        DispatchQueue.concurrentPerform(iterations: 256) { index in
            switch index % 4 {
            case 0: monitor.stop()
            case 1: monitor.record(.critical)
            case 2: monitor.record(.normal)
            default: _ = monitor.sample()
            }
        }
        XCTAssertNil(monitor.sample())
    }

    func testTransientCriticalEventTrimsOptionalSectorAndRecovers() async throws {
        typealias Stream = WorldSectorStream<Int, Int>
        let budget = try ledger()
        let monitor = try replay(budget)
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let active = Stream.Request(id: 1, origin: origin, residentBytes: 100)
        let spare = Stream.Request(id: 2, origin: origin, residentBytes: 100)
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
                                          maximumResidentBytes: 200, maximumConcurrentLoads: 1,
                                          residencyBudget: budget) { $0.id })
        func refresh(_ time: UInt64) async throws -> [Stream.Request] {
            let decision = try XCTUnwrap(monitor.sample(at: time))
            let target = try await stream.update(required: [active], optional: [spare], pressure: decision)
            await stream.waitForLoads()
            return target
        }
        monitor.record(.normal)
        let initial = try await refresh(0)
        XCTAssertEqual(initial, [active, spare])
        XCTAssertEqual(budget.snapshot.resident.logicalByteCount, 200)
        monitor.record(.critical)
        monitor.record(.normal)
        let reduced = try await refresh(1)
        XCTAssertEqual(reduced, [active])
        XCTAssertEqual(budget.snapshot.resident.logicalByteCount, 100)
        let payload = await stream.payload(for: active)
        XCTAssertEqual(payload, 1)
        let pending = try await refresh(6)
        XCTAssertEqual(pending, [active])
        let recovered = try await refresh(11)
        XCTAssertEqual(recovered, initial)
        XCTAssertEqual(budget.snapshot.resident.logicalByteCount, 200)
        try await stream.update([])
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
    }
}
