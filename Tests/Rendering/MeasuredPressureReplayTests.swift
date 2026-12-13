import AegisCore
import AegisMetal
import AegisPlatform
import Metal
import XCTest

final class MeasuredPressureReplayTests: XCTestCase {
    /// Use a small allocation in this process to cross deliberately low device
    /// thresholds. This does not induce or simulate a system pressure event.
    @MainActor
    func testMeasuredPressureSharesOneAllowanceAcrossSectorsAndMeshes() async throws {
        let mode = ProcessInfo.processInfo.environment["AEGIS_TEST_MEASURED_PRESSURE"]
        guard mode == "1" || mode == "180" else {
            throw XCTSkip("Set AEGIS_TEST_MEASURED_PRESSURE=1 or 180 for the Metal allocation replay.")
        }
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: [-1, 0, 0], normal: [0, 0, 1]),
            .init(position: [1, 0, 0], normal: [0, 0, 1]),
            .init(position: [0, 1, 0], normal: [0, 0, 1])
        ], indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let required = SceneMeshResourceTable.Entry(handle: .init(rawValue: 1), mesh: mesh)
        let detail = SceneMeshResourceTable.Entry(handle: .init(rawValue: 2), mesh: mesh)
        let table = try XCTUnwrap(SceneMeshResourceTable([required, detail]))
        let cost = SceneMeshResourceTable.logicalBytes(for: mesh)
        let budget = ResourceResidencyBudget(limits: try XCTUnwrap(.init(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 8192,
            maximumResidentEstimatedBytes: cost * 4, maximumInFlightRetirementEstimatedBytes: cost,
            maximumTotalEstimatedBytes: 16384, maximumTotalLogicalBytes: 16384, maximumLiveLeaseCount: 8)))
        var session: StreetMeshReplacementSession? = try .init(device: device, layout: .testStreet,
            table: table.withUploadBudget(budget), budgetBytes: 4 * cost, residencyBudget: budget)
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: required.handle))
        let view = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8], boxes: [],
                                                  meshPlacements: [placement]))
        typealias Stream = WorldSectorStream<Int, Int>
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: cost,
            maximumResidentBytes: cost * 2, maximumConcurrentLoads: 1, residencyBudget: budget) { $0.id })
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let active = Stream.Request(id: 0, origin: origin, residentBytes: cost)
        let spare = Stream.Request(id: 1, origin: origin, residentBytes: cost)
        try await stream.update([active, spare])
        await stream.waitForLoads()
        let baseline = UInt64(device.currentAllocatedSize)
        let mib = 1024 * 1024
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(
            budgetLimits: budget.limits,
            engineEstimateThresholds: XCTUnwrap(.init(lowWaterBytes: 4096, warningBytes: 8192, criticalBytes: 16384)),
            maximumOptionalAdmissionEstimatedBytes: UInt64(cost), maximumResidencyReductionEstimatedBytes: UInt64(cost),
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0,
            metalAllocationThresholds: XCTUnwrap(.init(lowWaterBytes: baseline + UInt64(4 * mib),
                warningBytes: baseline + UInt64(8 * mib), criticalBytes: baseline + UInt64(12 * mib))),
            observesSystemPressure: false))
        let monitor = try XCTUnwrap(NativeResourcePressureMonitor(budget: budget, configuration: config, device: device))
        defer { monitor.stop() }
        func demand(_ present: Bool) -> ResourcePressurePolicy.OptionalDemand {
            present ? .init(reductionBytes: UInt64(cost)) : .init(admissionBytes: UInt64(cost))
        }
        func apply(_ observation: NativeResourcePressureMonitor.Observation,
                   sectors: Int, meshes: Int) async throws {
            let owner = try XCTUnwrap(session)
            let hasSpare = await stream.payload(for: spare) != nil
            let grants = try XCTUnwrap(observation.decision.partition(for: [
                demand(hasSpare), demand(owner.installedHandles.contains(detail.handle))
            ]))
            try await stream.update(required: [active], optional: [spare], pressure: grants[0],
                                    atMonotonicTimeNanoseconds: observation.monotonicTimeNanoseconds,
                                    maximumSampleAgeNanoseconds: 0)
            await stream.waitForLoads()
            _ = try owner.adjustOptionalMeshes(table, protecting: view, pressure: grants[1])
            let payload = await stream.payload(for: active)
            let usage = await stream.usage
            XCTAssertEqual(payload, 0)
            XCTAssertEqual(usage.residentCount, sectors)
            XCTAssertTrue(owner.installedHandles.contains(required.handle))
            XCTAssertEqual(owner.installedHandles.count, meshes)
            XCTAssertEqual(budget.snapshot.liveLeaseCount, sectors + meshes)
            XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, cost * (sectors + meshes))
        }
        let start = ContinuousClock.now
        var cycles = 0
        repeat {
            var buffer: (any MTLBuffer)? = try autoreleasepool {
                try XCTUnwrap(device.makeBuffer(length: 16 * mib, options: .storageModeShared))
            }
            let high = try XCTUnwrap(monitor.observe())
            guard high.decision.activeSignals == .metalAllocation, high.decision.priority == .critical else {
                return XCTFail("Device allocation did not cross the controlled threshold")
            }
            try await apply(high, sectors: 2, meshes: 1)
            try await apply(XCTUnwrap(monitor.observe()), sectors: 1, meshes: 1)
            withExtendedLifetime(buffer) {}
            buffer = nil
            let deadline = ContinuousClock.now + .seconds(2)
            while UInt64(device.currentAllocatedSize) > baseline + UInt64(4 * mib) {
                guard ContinuousClock.now < deadline else { return XCTFail("Device allocation did not recover") }
                try await Task.sleep(for: .milliseconds(2))
            }
            let low = try XCTUnwrap(monitor.observe())
            XCTAssertEqual(low.decision.status, .recoveryPending)
            try await apply(low, sectors: 1, meshes: 1)
            try await apply(XCTUnwrap(monitor.observe()), sectors: 2, meshes: 1)
            try await apply(XCTUnwrap(monitor.observe()), sectors: 2, meshes: 2)
            cycles += 1
            if mode == "180" { try await Task.sleep(for: .milliseconds(200)) }
        } while mode == "180" && start.duration(to: .now) < .seconds(180)
        try await stream.update([])
        session = nil
        let end = try XCTUnwrap(monitor.observe()).residency
        XCTAssertEqual(end.liveLeaseCount, 0)
        XCTAssertEqual(end.currentEstimatedByteCount, 0)
        print("Measured pressure replay device=\(device.name) duration=\(start.duration(to: .now)) cycles=\(cycles) metalBaseline=\(baseline) metalPeak=\(try XCTUnwrap(end.peakMetalDeviceAllocationBytes)) metalEnd=\(try XCTUnwrap(end.metalDeviceAllocationBytes)) processPeak=\(try XCTUnwrap(end.peakProcessPhysicalFootprintBytes)) leasesEnd=\(end.liveLeaseCount)")
    }
}
