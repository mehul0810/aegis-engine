import AegisCore
import XCTest

final class QualifiedQualityProfilesTests: XCTestCase {
    private typealias Profiles = QualifiedQualityProfiles
    private typealias Advisor = QualityProfileAdvisor

    private func configuration(spatial: TechniqueCatalog.Fact = .supported,
                               mode: Profiles.Mode = .adaptive, revision: String = "current") throws
        -> (Profiles, Advisor, TechniqueCatalog, TechniqueCatalog.Environment) {
        let size = try XCTUnwrap(Advisor.Size(width: 1920, height: 1080))
        let half = try XCTUnwrap(Advisor.Size(width: 960, height: 540))
        let device = try XCTUnwrap(Advisor.Device(advertisedMaximumFPS: 60,
            physicalBudgetBytes: 4000, gpuBudgetBytes: 2000, supportsSpatial: true,
            supportsTemporal: false, thermal: .nominal))
        let advisor = try XCTUnwrap(Advisor(scopeID: 1, output: size, minimumQualityRank: 0,
                                           minimumFPS: 30, device: device))
        func row(id: UInt32, rank: Int, internalSize: Advisor.Size, technique: String,
                 reconstruction: Advisor.Reconstruction) -> Profiles.Candidate {
            let profile = Advisor.Profile(id: id, qualityRank: rank, requestedFPS: 30,
                output: size, internalSize: internalSize, reconstruction: reconstruction)
            let evidence = Advisor.Evidence(scopeID: 1, profile: profile, thermal: .nominal,
                presentedIntervalP95MS: 20, gpuFrameP95MS: 15, peakPhysicalBytes: 1000, peakGPUBytes: 500)
            return .init(evidence: evidence, techniqueID: technique, engineRevision: "current",
                         workloadID: "route", hardwareScopeID: "device")
        }
        let rows = [
            row(id: 2, rank: 2, internalSize: half, technique: "spatial", reconstruction: .spatial),
            row(id: 1, rank: 1, internalSize: size, technique: "native", reconstruction: .native)
        ]
        let measurement = try XCTUnwrap(TechniqueCatalog.Measurement(engineRevision: "current",
            workloadID: "route", hardwareScopeID: "device", cost: 1, benefit: 1))
        let catalog = try TechniqueCatalog([
            .init(id: "spatial", qualification: .qualified, requiredDeviceFeatures: ["spatial"],
                  qualificationEvidence: measurement, fallbackID: "native"),
            .init(id: "native", qualification: .qualified, qualificationEvidence: measurement)
        ])
        let environment = TechniqueCatalog.Environment(engineRevision: revision, workloadID: "route",
            hardwareScopeID: "device", apiAvailability: [:], deviceAvailability: .available,
            deviceSupport: ["spatial": spatial], resourceAvailability: [:])
        return (try XCTUnwrap(Profiles(candidates: rows, mode: mode)), advisor, catalog, environment)
    }

    func testTransitionRetainsOldProfileOnChangedCapabilityOrAllocationFailure() throws {
        let (profiles, advisor, catalog, environment) = try configuration()
        let current = try XCTUnwrap(profiles.initial(advisor: advisor, catalog: catalog, environment: environment))
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 100,
            maximumStagingEstimatedBytes: 100, maximumResidentEstimatedBytes: 100,
            maximumInFlightRetirementEstimatedBytes: 100, maximumTotalEstimatedBytes: 100,
            maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 8))
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(budgetLimits: limits,
            engineEstimateThresholds: XCTUnwrap(.init(lowWaterBytes: 20, warningBytes: 60, criticalBytes: 80)),
            maximumOptionalAdmissionEstimatedBytes: 25, maximumResidencyReductionEstimatedBytes: 20,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0, observesSystemPressure: false))
        var memory = ResourcePressurePolicy(configuration: config)
        let policy = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
            maximumPhysicsChanges: 2, cpuWarningRatio: 0.8, cpuCriticalRatio: 1))
        var coordinator = OptionalWorkOrchestrator.Coordinator(policy: policy)
        let ledger = ResourceResidencyBudget(limits: limits)
        func offer(at now: UInt64) throws -> OptionalWorkOrchestrator.Coordinator.RenderOffer {
            let pressure = memory.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                  monotonicTimeNanoseconds: now))
            let decision = try XCTUnwrap(coordinator.evaluateDetailed(pressure: pressure,
                cpuRatio: 0.2, gpuRatio: 1, storageRatio: 0.2, thermalLimited: false,
                sampledAt: now, now: now, maximumAge: 100, activePhysics: 2, physicsBytes: 10,
                streamingBytes: 10, currentRank: 2, minimumRank: 1, preferredRank: 2,
                overlapBytes: 10, transitionCooldown: 0))
            return try XCTUnwrap(decision.renderOffer)
        }
        let first = try offer(at: 1)
        XCTAssertNil(profiles.begin(for: first, from: current, advisor: advisor, catalog: catalog,
            environment: environment, coordinator: &coordinator, reservedOverlapBytes: 9, at: 1))
        let pending = try XCTUnwrap(profiles.begin(for: first, from: current, advisor: advisor,
            catalog: catalog, environment: environment, coordinator: &coordinator,
            reservedOverlapBytes: 10, at: 1))
        XCTAssertEqual(pending.target.profile.id, 1)
        let (_, _, _, changed) = try configuration(revision: "stale")
        XCTAssertNil(profiles.finish(pending, succeeded: true, advisor: advisor, catalog: catalog,
            environment: changed, coordinator: &coordinator, at: 1))
        let retry = try offer(at: 2)
        let second = try XCTUnwrap(profiles.begin(for: retry, from: current, advisor: advisor,
            catalog: catalog, environment: environment, coordinator: &coordinator,
            reservedOverlapBytes: 10, at: 2))
        XCTAssertEqual(profiles.finish(second, succeeded: true, advisor: advisor, catalog: catalog,
            environment: environment, coordinator: &coordinator, at: 2)?.profile.id, 1)
        XCTAssertNil(profiles.finish(second, succeeded: true, advisor: advisor, catalog: catalog,
            environment: environment, coordinator: &coordinator, at: 3))
    }

    func testSelectionNeverRelabelsProfileWithCatalogFallback() throws {
        let (profiles, advisor, catalog, environment) = try configuration()
        XCTAssertEqual(profiles.initial(advisor: advisor, catalog: catalog, environment: environment)?.profile.id, 2)
        let (_, _, _, unavailable) = try configuration(spatial: .unsupported)
        // Only the independently measured native row can be selected.
        let fallback = profiles.initial(advisor: advisor, catalog: catalog, environment: unavailable)
        XCTAssertEqual(fallback?.profile.id, 1)
        XCTAssertEqual(fallback?.technique.selectedID, "native")
        let (fixed, _, _, _) = try configuration(mode: .fixed(profileID: 2))
        XCTAssertNil(fixed.initial(advisor: advisor, catalog: catalog, environment: unavailable))
        let (_, _, _, stale) = try configuration(revision: "other")
        XCTAssertNil(profiles.initial(advisor: advisor, catalog: catalog, environment: stale))
    }
}
