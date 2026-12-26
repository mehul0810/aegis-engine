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
                             workload: String = "route-a", hardwareScopeID: String? = "test-gpu") -> Catalog.Environment {
        .init(engineRevision: revision, workloadID: workload, hardwareScopeID: hardwareScopeID,
              apiAvailability: ["metalfx.temporal": api],
              deviceSupport: ["apple.family.7": feature],
              resourceAvailability: ["history-buffer": resource])
    }

    private func techniques() -> [Catalog.Technique] {
        [
            .init(id: "native", qualification: .qualified,
                  qualificationEvidence: evidence()),
            .init(id: "temporal", qualification: .qualified,
                  requiredAPIs: ["metalfx.temporal"], requiredDeviceFeatures: ["apple.family.7"],
                  requiredResources: ["history-buffer"], parameterRanges: [
                    .init(name: "scale", minimum: 0.5, maximum: 1.0)
                  ], qualificationEvidence: evidence(), fallbackID: "native"),
            .init(id: "experimental-ray", qualification: .experimental,
                  requiredDeviceFeatures: ["apple.family.7"], fallbackID: "native"),
            .init(id: "planned-neural", qualification: .planned, fallbackID: "native")
        ]
    }

    func testUnsupportedDeviceUsesQualifiedFallbackWithReasonAndProvenance() throws {
        let catalog = try Catalog(techniques())
        let result = catalog.select(preferences: ["temporal"], environment: environment(feature: .unknown))

        XCTAssertEqual(result.selectedID, "native")
        XCTAssertEqual(result.reason, .declaredFallbackSelected)
        XCTAssertEqual(result.rejections, [.unmetDeviceFeature("apple.family.7", .unknown)])
        XCTAssertEqual(result.engineRevision, "engine-123")
        XCTAssertEqual(result.workloadID, "route-a")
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

    func testDependencyParametersMustSatisfyDeclaredRanges() throws {
        let evidence = evidence()
        let dependency = Catalog.Technique(
            id: "dependency", qualification: .qualified,
            parameterRanges: [.init(name: "scale", minimum: 0.25, maximum: 0.5)],
            qualificationEvidence: evidence
        )
        let parent = Catalog.Technique(
            id: "parent", qualification: .qualified, dependencies: ["dependency"],
            parameterRanges: [.init(name: "scale", minimum: 0.5, maximum: 1)],
            qualificationEvidence: evidence, fallbackID: "fallback"
        )
        let fallback = Catalog.Technique(id: "fallback", qualification: .qualified,
                                         parameterRanges: [.init(name: "scale", minimum: 0, maximum: 1)],
                                         qualificationEvidence: evidence)
        let catalog = try Catalog([dependency, parent, fallback])
        let result = catalog.select(preferences: ["parent"], parameters: ["scale": 0.8],
                                    environment: environment())

        XCTAssertEqual(result.selectedID, "fallback")
        XCTAssertEqual(result.rejections, [.unmetDependency("dependency")])
    }

    func testDependencyOnlyValidatesParametersItDeclares() throws {
        let dependency = Catalog.Technique(id: "dependency", qualification: .qualified,
                                           qualificationEvidence: evidence())
        let parent = Catalog.Technique(id: "parent", qualification: .qualified, dependencies: ["dependency"],
                                        parameterRanges: [.init(name: "scale", minimum: 0.5, maximum: 1)],
                                        qualificationEvidence: evidence())
        let catalog = try Catalog([dependency, parent])

        let result = catalog.select(preferences: ["parent"], parameters: ["scale": 0.8],
                                    environment: environment())

        XCTAssertEqual(result.selectedID, "parent")
        XCTAssertEqual(result.reason, .preferredTechniqueAvailable)
        XCTAssertTrue(result.rejections.isEmpty)
    }

    func testDecisionReasonDistinguishesFallbacksFromAlternatePreferences() throws {
        let fallback = Catalog.Technique(id: "fallback", qualification: .experimental)
        let primary = Catalog.Technique(id: "primary", qualification: .qualified,
                                        requiredAPIs: ["unavailable"], qualificationEvidence: evidence(),
                                        fallbackID: "fallback")
        let catalog = try Catalog([primary, fallback])
        let fromFallback = catalog.select(preferences: ["primary"], explicitOptIn: ["fallback"],
                                          environment: environment())
        XCTAssertEqual(fromFallback.selectedID, "fallback")
        XCTAssertEqual(fromFallback.reason, .declaredFallbackSelected)

        let alternative = catalog.select(preferences: ["missing", "fallback"], explicitOptIn: ["fallback"],
                                         environment: environment())
        XCTAssertEqual(alternative.selectedID, "fallback")
        XCTAssertEqual(alternative.reason, .preferredAlternativeSelected)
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
        XCTAssertThrowsError(try Catalog(document: .init(schemaVersion: 3, techniques: techniques()))) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .unsupportedSchemaVersion(3))
        }
        let oversizedData = Data(repeating: 0x20, count: Catalog.maximumRegistryJSONBytes + 1)
        XCTAssertThrowsError(try Catalog.loadRegistry(from: oversizedData)) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .registryPayloadTooLarge)
        }
    }

    func testRegistryNestingIsBoundedBeforeDecodeAndQuotedBracketsAreIgnored() throws {
        let textWithManyBrackets = String(repeating: "[", count: Catalog.maximumRegistryJSONNestingDepth + 1)
            + "\\\"still a string\\\""
        let quotedTechnique = Catalog.Technique(id: textWithManyBrackets, qualification: .experimental)
        XCTAssertNoThrow(try Catalog.loadRegistry(from: JSONEncoder().encode(
            Catalog.RegistryDocument(techniques: [quotedTechnique])
        )))

        let depth = Catalog.maximumRegistryJSONNestingDepth + 1
        let nestedValue = String(repeating: "[", count: depth) + "null"
            + String(repeating: "]", count: depth)
        let deeplyNested = Data(("{\"schemaVersion\":2,\"techniques\":[],\"ignored\":"
            + nestedValue + "}").utf8)
        XCTAssertThrowsError(try Catalog.loadRegistry(from: deeplyNested)) { error in
            XCTAssertEqual(error as? Catalog.ValidationError, .registryNestingExceeded)
        }
    }

    func testRegistryRejectsNonUTF8BeforeByteLevelNestingScan() throws {
        let nested = String(repeating: "[", count: Catalog.maximumRegistryJSONNestingDepth + 1)
            + "null" + String(repeating: "]", count: Catalog.maximumRegistryJSONNestingDepth + 1)
        let source = #"{"schemaVersion":2,"techniques":[],"text":"∈ [{ brackets }]","ignored":"#
            + nested + "\"}"
        let units = Array(source.utf16)
        let scalars = source.unicodeScalars.map(\.value)
        let encodings: [Data] = [
            Data(units.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }),
            Data(units.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }),
            Data(scalars.flatMap { [UInt8(($0 >> 24) & 0xFF), UInt8(($0 >> 16) & 0xFF),
                                    UInt8(($0 >> 8) & 0xFF), UInt8($0 & 0xFF)] }),
            Data(scalars.flatMap { [UInt8($0 & 0xFF), UInt8(($0 >> 8) & 0xFF),
                                    UInt8(($0 >> 16) & 0xFF), UInt8(($0 >> 24) & 0xFF)] })
        ]
        for encoded in encodings {
            XCTAssertThrowsError(try Catalog.loadRegistry(from: encoded)) { error in
                XCTAssertEqual(error as? Catalog.ValidationError, .registryEncodingInvalid)
            }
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

        let future = Catalog.Technique(id: "future", contractVersion: 3, qualification: .experimental)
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

    func testRequestBoundsRejectionsBoundInvalidSerializedProvenance() throws {
        let catalog = try Catalog(techniques())
        let oversized = String(repeating: "x", count: Catalog.maximumIdentifierUTF8Bytes + 1)

        let invalidRequiredProvenance = catalog.select(
            preferences: ["temporal"],
            environment: environment(revision: oversized, workload: oversized, hardwareScopeID: oversized)
        )
        XCTAssertNil(invalidRequiredProvenance.selectedID)
        XCTAssertEqual(invalidRequiredProvenance.rejections, [.requestExceedsBounds])
        XCTAssertEqual(invalidRequiredProvenance.engineRevision, "invalid")
        XCTAssertEqual(invalidRequiredProvenance.workloadID, "invalid")
        XCTAssertNil(invalidRequiredProvenance.hardwareScopeID)
        let invalidRequiredJSON = try JSONEncoder().encode(invalidRequiredProvenance)
        XCTAssertLessThan(invalidRequiredJSON.count, 512)
        XCTAssertFalse(String(decoding: invalidRequiredJSON, as: UTF8.self).contains(oversized))

        let invalidOptionalProvenance = catalog.select(
            preferences: ["temporal"],
            environment: environment(hardwareScopeID: oversized)
        )
        XCTAssertNil(invalidOptionalProvenance.selectedID)
        XCTAssertEqual(invalidOptionalProvenance.rejections, [.requestExceedsBounds])
        XCTAssertEqual(invalidOptionalProvenance.engineRevision, "engine-123")
        XCTAssertEqual(invalidOptionalProvenance.workloadID, "route-a")
        XCTAssertNil(invalidOptionalProvenance.hardwareScopeID)
        let invalidOptionalJSON = try JSONEncoder().encode(invalidOptionalProvenance)
        XCTAssertLessThan(invalidOptionalJSON.count, 512)
        XCTAssertFalse(String(decoding: invalidOptionalJSON, as: UTF8.self).contains(oversized))
    }

    func testRequestBoundsRejectionRetainsValidProvenance() throws {
        let catalog = try Catalog(techniques())
        let preferences = Array(repeating: "temporal", count: Catalog.maximumPreferenceCount + 1)

        let result = catalog.select(preferences: preferences, environment: environment())

        XCTAssertNil(result.selectedID)
        XCTAssertEqual(result.rejections, [.requestExceedsBounds])
        XCTAssertEqual(result.engineRevision, "engine-123")
        XCTAssertEqual(result.workloadID, "route-a")
        XCTAssertEqual(result.hardwareScopeID, "test-gpu")
    }

    func testAggregateDeviceFailureCannotBeOverriddenByStalePositiveFeatures() throws {
        let native = Catalog.Technique(id: "cpu", qualification: .qualified,
            qualificationEvidence: evidence())
        let gpu = Catalog.Technique(id: "gpu", qualification: .qualified,
            requiredDeviceFeatures: ["feature"], qualificationEvidence: evidence(), fallbackID: "cpu")
        let dependent = Catalog.Technique(id: "dependent", qualification: .qualified,
            dependencies: ["gpu"], qualificationEvidence: evidence(), fallbackID: "cpu")
        let catalog = try Catalog([native, gpu, dependent])
        for state in [Catalog.Fact.unavailable, .unsupported, .failed] {
            let env = Catalog.Environment(engineRevision: "engine-123", workloadID: "route-a",
                hardwareScopeID: "test-gpu", apiAvailability: [:], deviceAvailability: state,
                deviceSupport: ["feature": .supported], resourceAvailability: [:])
            let direct = catalog.select(preferences: ["gpu"], environment: env)
            XCTAssertEqual(direct.selectedID, "cpu")
            XCTAssertEqual(direct.rejections, [.unmetDeviceFeature("feature", state)])
            let indirect = catalog.select(preferences: ["dependent"], environment: env)
            XCTAssertEqual(indirect.selectedID, "cpu")
            XCTAssertEqual(indirect.rejections, [.unmetDependency("gpu")])
        }
    }
}
