import AegisCore
import XCTest

final class QualityProfileAdvisorTests: XCTestCase {
    private typealias Advisor = QualityProfileAdvisor

    private func advisor(maximumFPS: Int = 120, activeRefreshHz: Double? = nil, spatial: Bool = true, temporal: Bool = true,
                         thermal: Advisor.Thermal = .nominal) throws -> Advisor {
        let output = try XCTUnwrap(Advisor.Size(width: 3840, height: 2160))
        let device = try XCTUnwrap(Advisor.Device(advertisedMaximumFPS: maximumFPS, activeRefreshHz: activeRefreshHz,
                                                  physicalBudgetBytes: 5_000,
                                                  gpuBudgetBytes: 2_000, supportsSpatial: spatial,
                                                  supportsTemporal: temporal, thermal: thermal))
        return try XCTUnwrap(Advisor(scopeID: 7, output: output, minimumQualityRank: 2, minimumFPS: 30, device: device))
    }

    private func evidence(id: UInt32 = 1, scope: UInt64 = 7, rank: Int = 2, fps: Int = 60,
                          outputWidth: Int = 3840, reconstruction: Advisor.Reconstruction = .spatial,
                          thermal: Advisor.Thermal = .nominal, cadence: Double = 15, gpu: Double = 10,
                          physical: UInt64 = 4_000, gpuBytes: UInt64 = 1_500) throws -> Advisor.Evidence {
        let output = try XCTUnwrap(Advisor.Size(width: outputWidth, height: 2160))
        let internalSize = try XCTUnwrap(Advisor.Size(width: 1920, height: 1080))
        let profile = Advisor.Profile(id: id, qualityRank: rank, requestedFPS: fps, output: output,
                                      internalSize: internalSize, reconstruction: reconstruction)
        return .init(scopeID: scope, profile: profile, thermal: thermal, presentedIntervalP95MS: cadence,
                     gpuFrameP95MS: gpu, peakPhysicalBytes: physical, peakGPUBytes: gpuBytes)
    }

    func testCallerOrderAndMeasuredCapsChooseDifferentProfiles() throws {
        let candidates = try [evidence(id: 1, fps: 120, reconstruction: .temporal, cadence: 8, gpu: 7),
                              evidence(id: 2, fps: 60), evidence(id: 3, fps: 30, cadence: 28, gpu: 24)]
        XCTAssertEqual(try advisor().recommend(in: candidates, maximumCandidates: 3)?.id, 1)
        XCTAssertEqual(try advisor(maximumFPS: 60, temporal: false).recommend(in: candidates, maximumCandidates: 3)?.id, 2)
        XCTAssertEqual(try advisor(maximumFPS: 30).recommend(in: candidates, maximumCandidates: 3)?.id, 3)
        XCTAssertNil(try advisor().recommend(in: candidates, maximumCandidates: 2))
        XCTAssertNil(try advisor().recommend(in: [evidence(rank: 1)], maximumCandidates: 3))
    }

    func testActiveModeCapsPreviouslyMeasuredHighRefreshProfile() throws {
        let candidates = try [evidence(id: 1, fps: 120, cadence: 8, gpu: 7), evidence(id: 2, fps: 60)]
        let policy = try advisor(activeRefreshHz: 60)
        XCTAssertEqual(policy.rejection(for: candidates[0]), .displayRate)
        XCTAssertEqual(policy.recommend(in: candidates, maximumCandidates: 2)?.id, 2)
    }

    func testRejectionsDoNotSubstituteCapabilitiesOrMeasurements() throws {
        let policy = try advisor(spatial: false, temporal: false)
        XCTAssertEqual(try policy.rejection(for: evidence()), .unavailableReconstruction)
        let available = try advisor()
        XCTAssertEqual(try available.rejection(for: evidence(scope: 9)), .wrongEvidenceScope)
        XCTAssertEqual(try available.rejection(for: evidence(rank: 1)), .insufficientQuality)
        XCTAssertEqual(try available.rejection(for: evidence(outputWidth: 2560)), .wrongOutputSize)
        XCTAssertEqual(try available.rejection(for: evidence(fps: 24)), .displayRate)
        XCTAssertEqual(try available.rejection(for: evidence(reconstruction: .native)), .malformedEvidence)
        XCTAssertEqual(try available.rejection(for: evidence(cadence: .nan)), .malformedEvidence)
        XCTAssertEqual(try available.rejection(for: evidence(cadence: 17)), .exceededFrameBudget)
        XCTAssertEqual(try available.rejection(for: evidence(gpu: 17)), .exceededFrameBudget)
        XCTAssertEqual(try available.rejection(for: evidence(physical: 5_001)), .exceededPhysicalBudget)
        XCTAssertEqual(try available.rejection(for: evidence(gpuBytes: 2_001)), .exceededGPUBudget)
        XCTAssertEqual(try advisor(thermal: .fair).rejection(for: evidence()), .insufficientThermalEvidence)
        XCTAssertNil(try advisor(thermal: .fair).rejection(for: evidence(thermal: .fair)))
        XCTAssertNil(Advisor.Size(width: .max, height: 2))
    }
}
