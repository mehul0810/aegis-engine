import XCTest
@testable import AegisCore

final class TechniqueCatalogTests: XCTestCase {
    private typealias Catalog = TechniqueCatalog

    private func evidence(revision: String = "engine-123", workload: String = "route-a",
                          hardwareScopeID: String = "test-gpu") -> Catalog.Measurement {
        Catalog.Measurement(engineRevision: revision, workloadID: workload, hardwareScopeID: hardwareScopeID,
                            cost: 1.25, benefit: 0.8)!
    }

    private func environment(api: Catalog.Fact = .available, feature: Catalog.Fact = .supported,
                             resource: Catalog.Fact = .available, revision: String = "engine-123",
                             workload: String = "route-a", hardwareScopeID: String? = "test-gpu",
                             deviceAvailability: Catalog.Fact = .available,
                             commandQueueAvailability: Catalog.Fact = .available) -> Catalog.Environment {
        .init(engineRevision: revision, workloadID: workload, hardwareScopeID: hardwareScopeID,
              apiAvailability: ["metalfx.temporal": api], deviceAvailability: deviceAvailability,
              deviceSupport: ["apple.family.7": feature], commandQueueAvailability: commandQueueAvailability,
              resourceAvailability: ["history-buffer": resource])
    }

    private func techniques() -> [Catalog.Technique] {
        [
            .init(id: "native", qualification: .qualified, requiresDevice: true,
                  qualificationEvidence: evidence()),
            .init(id: "temporal", qualification: .qualified, requiresDevice: true,
                  requiresCommandQueue: true,
                  requiredAPIs: ["metalfx.temporal"], requiredDeviceFeatures: ["apple.family.7"],
                  requiredResources: ["history-buffer"], parameterRanges: [
                    .init(name: "scale", minimum: 0.5, maximum: 1.0)
                  ], qualificationEvidence: evidence(), fallbackID: "native"),
            .init(id: "experimental-ray", qualification: .experimental, requiresDevice: true,
                  requiredDeviceFeatures: ["apple.family.7"], fallbackID: "native"),
            .init(id: "planned-neural", qualification: .planned, fallbackID: "native")
        ]
    }

    func testUnsupportedDeviceUsesQualifiedFallbackWithReasonAndProvenance() throws {
        let catalog = try Catalog(techniques())
        let result = catalog.select(preferences: ["temporal"], environment: environment(feature: .unknown))

        XCTAssertEqual(result.selectedID, "native")
        XCTAssertEqual(result.reason, .qualifiedFallbackSelected)
        XCTAssertEqual(result.rejections, [.unmetDeviceFeature("apple.family.7", .unknown)])
        XCTAssertEqual(result.engineRevision, "engine-123")
        XCTAssertEqual(result.workloadID, "route-a")
    }

    func testMissingAndUnknownDeviceQueueFactsChooseSafeFallbacks() throws {
        let catalog = try Catalog([
            .init(id: "gpu-path", qualification: .experimental, requiresDevice: true,
                  requiresCommandQueue: true, fallbackID: "cpu-path"),
            .init(id: "cpu-path", qualification: .experimental),
        ])

        let noDevice = catalog.select(preferences: ["gpu-path"], explicitOptIn: ["gpu-path", "cpu-path"],
                                      environment: environment(deviceAvailability: .unavailable))
        XCTAssertEqual(noDevice.selectedID, "cpu-path")
        XCTAssertEqual(noDevice.reason, .qualifiedFallbackSelected)
        XCTAssertEqual(noDevice.rejections, [.deviceUnavailable(.unavailable)])

        let unknownQueue = catalog.select(preferences: ["gpu-path"], explicitOptIn: ["gpu-path", "cpu-path"],
                                          environment: environment(commandQueueAvailability: .unknown))
        XCTAssertEqual(unknownQueue.selectedID, "cpu-path")
        XCTAssertEqual(unknownQueue.rejections, [.commandQueueUnavailable(.unknown)])
    }

    func testSecondPreferredTechniqueIsNotReportedAsFallback() throws {
        let result = try Catalog(techniques()).select(preferences: ["not-registered", "native"],
                                                      environment: environment())
        XCTAssertEqual(result.requestedID, "not-registered")
        XCTAssertEqual(result.selectedID, "native")
        XCTAssertEqual(result.reason, .alternatePreferenceAvailable)
        XCTAssertEqual(result.rejections, [.unknownTechnique("not-registered")])
    }

    func testMissingAPIsAndDynamicResourcesFailClosed() throws {
        let catalog = try Catalog(techniques())
        for state in [Catalog.Fact.unknown, .unavailable, .unsupported, .failed] {
            let result = catalog.select(preferences: ["temporal"], environment: environment(api: state))
            XCTAssertEqual(result.selectedID, "native")
            XCTAssertEqual(result.rejections.first, .unmetAPI("metalfx.temporal", state))
        }
        let noHistory = catalog.select(preferences: ["temporal"], environment: environment(resource: .unavailable))
        XCTAssertEqual(noHistory.selectedID, "native")
        XCTAssertEqual(noHistory.rejections, [.unavailableResource("history-buffer", .unavailable)])
    }

    func testExperimentalRequiresExplicitOptInAndPlannedNeverSelects() throws {
        let catalog = try Catalog(techniques())
        let withheld = catalog.select(preferences: ["experimental-ray"], environment: environment())
        XCTAssertEqual(withheld.selectedID, "native")
        XCTAssertEqual(withheld.rejections, [.experimentalOptInRequired("experimental-ray")])

        let optedIn = catalog.select(preferences: ["experimental-ray"], explicitOptIn: ["experimental-ray"],
                                     environment: environment())
        XCTAssertEqual(optedIn.selectedID, "experimental-ray")
        XCTAssertEqual(optedIn.reason, .preferredTechniqueAvailable)

        let planned = catalog.select(preferences: ["planned-neural"], environment: environment())
        XCTAssertEqual(planned.selectedID, "native")
        XCTAssertEqual(planned.rejections, [.qualificationNotSelectable("planned-neural")])
    }

    func testQualifiedEvidenceMustMatchExactRevisionWorkloadAndHardwareScope() throws {
        let catalog = try Catalog(techniques())
        for current in [environment(revision: "engine-124"), environment(workload: "route-b"),
                        environment(hardwareScopeID: "other-gpu")] {
            let result = catalog.select(preferences: ["temporal"], environment: current)
            XCTAssertNil(result.selectedID, "A stale baseline must not be selected as a fallback.")
            XCTAssertEqual(result.rejections, [
                .missingOrStaleEvidence("temporal"), .missingOrStaleEvidence("native")
            ])
        }
    }

    func testSharedDependencyGraphIsEvaluatedOncePerNode() throws {
        let catalog = try Catalog((0..<80).map { index in
            let dependencies = ((index + 1)..<min(index + 3, 80)).map { "node-\($0)" }
            return Catalog.Technique(id: "node-\(index)", qualification: .qualified,
                                     dependencies: dependencies, qualificationEvidence: evidence())
        })
        let result = catalog.select(preferences: ["node-0"], environment: environment())
        XCTAssertEqual(result.selectedID, "node-0")
    }

    func testParameterRangesAndDependencyCyclesAreValidated() throws {
        let catalog = try Catalog(techniques())
        let accepted = catalog.select(preferences: ["temporal"], parameters: ["scale": 0.5],
                                      environment: environment())
        XCTAssertEqual(accepted.selectedID, "temporal")
        let rejected = catalog.select(preferences: ["temporal"], parameters: ["scale": 1.01],
                                      environment: environment())
        XCTAssertNil(rejected.selectedID)
        XCTAssertEqual(rejected.rejections, [.invalidParameter("scale"), .invalidParameter("scale")])

        let cyclic = [
            Catalog.Technique(id: "a", qualification: .qualified, dependencies: ["b"],
                              qualificationEvidence: evidence()),
            Catalog.Technique(id: "b", qualification: .qualified, dependencies: ["a"],
                              qualificationEvidence: evidence())
        ]
        XCTAssertThrowsError(try Catalog(cyclic)) { error in
            guard case .dependencyCycle = error as? Catalog.ValidationError else {
                return XCTFail("Expected dependency cycle validation error, got \(error)")
            }
        }
    }

    func testInvalidMeasurementAndRequirementRangesAreRejectedAtConstruction() {
        XCTAssertNil(Catalog.Measurement(engineRevision: "", workloadID: "route-a", hardwareScopeID: "test-gpu",
                                         cost: 1, benefit: 1))
        XCTAssertNil(Catalog.Measurement(engineRevision: "engine-123", workloadID: "route-a", hardwareScopeID: "",
                                         cost: 1, benefit: 1))
        XCTAssertNil(Catalog.Measurement(engineRevision: "engine-123", workloadID: "route-a",
                                         hardwareScopeID: "test-gpu", cost: .infinity, benefit: 1))

        let invalidRange = Catalog.Technique(
            id: "bad-range", qualification: .experimental,
            parameterRanges: [.init(name: "scale", minimum: 1, maximum: 0)]
        )
        XCTAssertThrowsError(try Catalog([invalidRange]))
        XCTAssertThrowsError(try Catalog([.init(id: "unmeasured", qualification: .qualified)])) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .missingQualificationEvidence("unmeasured"))
        }
    }

    func testRegistryDocumentHasAnExplicitSchemaVersionAndDecisionsAreSerializable() throws {
        let document = Catalog.RegistryDocument(techniques: techniques())
        let encoded = try JSONEncoder().encode(document)
        let decoded = try JSONDecoder().decode(Catalog.RegistryDocument.self, from: encoded)
        let catalog = try Catalog.loadRegistry(from: encoded)
        let decision = catalog.select(preferences: ["temporal"], environment: environment())
        let roundTrip = try JSONDecoder().decode(Catalog.Decision.self, from: JSONEncoder().encode(decision))

        XCTAssertEqual(decoded.schemaVersion, Catalog.RegistryDocument.currentSchemaVersion)
        XCTAssertEqual(roundTrip, decision)
        XCTAssertThrowsError(try Catalog(document: .init(schemaVersion: 4, techniques: techniques()))) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .unsupportedSchemaVersion(4))
        }
        let oversizedData = Data(repeating: 0x20, count: Catalog.maximumRegistryJSONBytes + 1)
        XCTAssertThrowsError(try Catalog.loadRegistry(from: oversizedData)) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .registryPayloadTooLarge)
        }
    }

    func testRegistryRejectsDeepNestingBeforeFoundationDecoding() {
        let nestedValue = String(repeating: "[", count: Catalog.maximumRegistryJSONDepth + 1)
            + "0"
            + String(repeating: "]", count: Catalog.maximumRegistryJSONDepth + 1)
        let source = "{\"schemaVersion\":\(Catalog.RegistryDocument.currentSchemaVersion),\"techniques\":[],\"ignored\":\(nestedValue)}"

        XCTAssertThrowsError(try Catalog.loadRegistry(from: Data(source.utf8))) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .registryNestingTooDeep)
        }
    }

    func testRegistryStructuralScanIgnoresQuotedBracketsAndHonorsTokenBudget() throws {
        let quotedBrackets = String(repeating: "[", count: Catalog.maximumRegistryJSONDepth + 4)
            + "\\\""
            + String(repeating: "{", count: Catalog.maximumRegistryJSONDepth + 4)
            + "\\\\"
            + String(repeating: "]", count: Catalog.maximumRegistryJSONDepth + 4)
        let validDocument: [String: Any] = [
            "schemaVersion": Catalog.RegistryDocument.currentSchemaVersion,
            "techniques": [],
            "ignored": quotedBrackets,
        ]
        let validData = try JSONSerialization.data(withJSONObject: validDocument)
        XCTAssertNoThrow(try Catalog.loadRegistry(from: validData))

        let values = String(repeating: "0,", count: Catalog.maximumRegistryJSONTokens + 1) + "0"
        let oversizedStructure = Data(
            ("{\"schemaVersion\":\(Catalog.RegistryDocument.currentSchemaVersion),\"techniques\":[],\"ignored\":[" + values + "]}").utf8
        )
        XCTAssertLessThan(oversizedStructure.count, Catalog.maximumRegistryJSONBytes)
        XCTAssertThrowsError(try Catalog.loadRegistry(from: oversizedStructure)) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .registryTokenBudgetExceeded)
        }
    }

    func testFallbackCyclesAreRejected() {
        let cycle = [
            Catalog.Technique(id: "a", qualification: .experimental, fallbackID: "b"),
            Catalog.Technique(id: "b", qualification: .experimental, fallbackID: "a")
        ]
        XCTAssertThrowsError(try Catalog(cycle)) { error in
            guard case .fallbackCycle = error as? Catalog.ValidationError else {
                return XCTFail("Expected fallback cycle validation error, got \(error)")
            }
        }
    }

    func testDecodedInvalidMeasurementsAndUnknownTechniqueVersionsAreRejected() throws {
        let valid = Catalog.Technique(id: "measured", qualification: .qualified,
                                      qualificationEvidence: evidence())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        var measurement = try XCTUnwrap(object["qualificationEvidence"] as? [String: Any])
        measurement["cost"] = -1.0
        object["qualificationEvidence"] = measurement
        let invalidData = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(Catalog.Technique.self, from: invalidData)
        XCTAssertThrowsError(try Catalog([decoded])) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .invalidMeasurement("measured"))
        }

        let future = Catalog.Technique(id: "future", contractVersion: 4, qualification: .experimental)
        XCTAssertThrowsError(try Catalog([future])) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .invalidContractVersion("future"))
        }
    }

    func testRegistryAndSelectionWorkAreBounded() throws {
        let oversizedCatalog = (0...Catalog.maximumTechniqueCount).map {
            Catalog.Technique(id: "technique-\($0)", qualification: .experimental)
        }
        XCTAssertThrowsError(try Catalog(oversizedCatalog)) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .tooManyTechniques)
        }

        let tooManyRequirements = Catalog.Technique(
            id: "many-requirements", qualification: .experimental,
            requiredAPIs: (0...Catalog.maximumRequirementsPerTechnique).map { "api-\($0)" }
        )
        XCTAssertThrowsError(try Catalog([tooManyRequirements])) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .tooManyRequirements("many-requirements"))
        }

        let catalog = try Catalog(techniques())
        let tooManyPreferences = Array(repeating: "temporal", count: Catalog.maximumPreferenceCount + 1)
        let decision = catalog.select(preferences: tooManyPreferences, environment: environment())
        XCTAssertNil(decision.selectedID)
        XCTAssertEqual(decision.rejections, [.requestExceedsBounds])

        let tooManyOptIns = Set((0...Catalog.maximumPreferenceCount).map { "experimental-\($0)" })
        let oversizedOptIn = catalog.select(preferences: ["temporal"], explicitOptIn: tooManyOptIns,
                                            environment: environment())
        XCTAssertNil(oversizedOptIn.selectedID)
        XCTAssertEqual(oversizedOptIn.rejections, [.requestExceedsBounds])

        let oversizedName = String(repeating: "x", count: Catalog.maximumIdentifierUTF8Bytes + 1)
        let oversizedID = catalog.select(preferences: [oversizedName], environment: environment())
        XCTAssertNil(oversizedID.selectedID)
        XCTAssertEqual(oversizedID.rejections, [.requestExceedsBounds])
        let oversizedParameter = catalog.select(preferences: ["temporal"],
                                                parameters: [oversizedName: 1], environment: environment())
        XCTAssertNil(oversizedParameter.selectedID)
        XCTAssertEqual(oversizedParameter.rejections, [.requestExceedsBounds])
    }
}
