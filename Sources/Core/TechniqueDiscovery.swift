import Foundation

/// Platform-neutral, fail-closed selection of an engine technique from queried facts.
/// Static API/device facts and dynamic resource availability are supplied separately.
public struct TechniqueCatalog: Sendable {
    public static let maximumRegistryJSONBytes = 1_048_576
    public static let maximumRegistryJSONNestingDepth = 64
    public static let maximumTechniqueCount = 256
    public static let maximumRequirementsPerTechnique = 64
    public static let maximumParametersPerTechnique = 64
    public static let maximumIdentifierUTF8Bytes = 128
    public static let maximumPreferenceCount = 64
    public static let maximumSelectionParameterCount = 64

    // Rejected decisions serialize invalid required provenance as this bounded sentinel.
    // Invalid optional hardware scope is omitted.
    private static let invalidProvenanceSentinel = "invalid"

    public enum Qualification: String, Codable, Sendable {
        case planned
        case experimental
        case qualified
    }

    public enum Fact: String, Codable, Sendable {
        case available
        case supported
        case unsupported
        case unavailable
        case failed
        case unknown
    }

    /// Cost and benefit are caller-defined nonnegative measurements for one frozen workload.
    public struct Measurement: Codable, Equatable, Sendable {
        public let engineRevision: String
        public let workloadID: String
        public let hardwareScopeID: String
        public let cost: Double
        public let benefit: Double

        public init?(engineRevision: String, workloadID: String, hardwareScopeID: String,
                     cost: Double, benefit: Double) {
            guard !engineRevision.isEmpty, !workloadID.isEmpty, !hardwareScopeID.isEmpty,
                  hardwareScopeID.utf8.count <= TechniqueCatalog.maximumIdentifierUTF8Bytes,
                  cost.isFinite, cost >= 0, benefit.isFinite, benefit >= 0 else { return nil }
            self.engineRevision = engineRevision
            self.workloadID = workloadID
            self.hardwareScopeID = hardwareScopeID
            self.cost = cost
            self.benefit = benefit
        }
    }

    public struct ParameterRange: Codable, Equatable, Sendable {
        public let name: String
        public let minimum: Double
        public let maximum: Double

        public init(name: String, minimum: Double, maximum: Double) {
            self.name = name
            self.minimum = minimum
            self.maximum = maximum
        }

        fileprivate var isValid: Bool {
            !name.isEmpty && minimum.isFinite && maximum.isFinite && minimum <= maximum
        }
    }

    public struct Technique: Codable, Sendable {
        public static let currentContractVersion: UInt16 = 2

        public let id: String
        public let contractVersion: UInt16
        public let qualification: Qualification
        public let requiredAPIs: [String]
        public let requiredDeviceFeatures: [String]
        public let requiredResources: [String]
        public let dependencies: [String]
        public let parameterRanges: [ParameterRange]
        public let qualificationEvidence: Measurement?
        public let fallbackID: String?

        public init(id: String, contractVersion: UInt16 = 2, qualification: Qualification,
                    requiredAPIs: [String] = [], requiredDeviceFeatures: [String] = [],
                    requiredResources: [String] = [], dependencies: [String] = [],
                    parameterRanges: [ParameterRange] = [], qualificationEvidence: Measurement? = nil,
                    fallbackID: String? = nil) {
            self.id = id
            self.contractVersion = contractVersion
            self.qualification = qualification
            self.requiredAPIs = requiredAPIs
            self.requiredDeviceFeatures = requiredDeviceFeatures
            self.requiredResources = requiredResources
            self.dependencies = dependencies
            self.parameterRanges = parameterRanges
            self.qualificationEvidence = qualificationEvidence
            self.fallbackID = fallbackID
        }
    }

    public struct Environment: Codable, Sendable {
        public let engineRevision: String
        public let workloadID: String
        public let hardwareScopeID: String?
        public let apiAvailability: [String: Fact]
        public let deviceAvailability: Fact
        public let deviceSupport: [String: Fact]
        public let commandQueueAvailability: Fact
        public let resourceAvailability: [String: Fact]

        public init(engineRevision: String, workloadID: String, hardwareScopeID: String? = nil,
                    apiAvailability: [String: Fact], deviceAvailability: Fact = .unknown,
                    deviceSupport: [String: Fact], commandQueueAvailability: Fact = .unknown,
                    resourceAvailability: [String: Fact]) {
            self.engineRevision = engineRevision
            self.workloadID = workloadID
            self.hardwareScopeID = hardwareScopeID
            self.apiAvailability = apiAvailability
            self.deviceAvailability = deviceAvailability
            self.deviceSupport = deviceSupport
            self.commandQueueAvailability = commandQueueAvailability
            self.resourceAvailability = resourceAvailability
        }
    }

    public enum Rejection: Codable, Equatable, Sendable {
        case requestExceedsBounds
        case unknownTechnique(String)
        case qualificationNotSelectable(String)
        case experimentalOptInRequired(String)
        case missingOrStaleEvidence(String)
        case unmetAPI(String, Fact)
        case unmetDeviceFeature(String, Fact)
        case unavailableResource(String, Fact)
        case invalidParameter(String)
        case unmetDependency(String)
    }

    public enum DecisionReason: String, Codable, Sendable {
        case preferredTechniqueAvailable = "preferred_technique_available"
        case preferredAlternativeSelected = "preferred_alternative_selected"
        case declaredFallbackSelected = "declared_fallback_selected"
        case noSelectableTechnique = "no_selectable_technique"
    }

    /// A serializable selection result. On a bounds rejection, invalid required provenance uses
    /// the `invalid` sentinel and invalid optional hardware scope is omitted.
    public struct Decision: Codable, Equatable, Sendable {
        public let requestedID: String
        public let selectedID: String?
        public let reason: DecisionReason
        public let rejections: [Rejection]
        public let engineRevision: String
        public let workloadID: String
        public let hardwareScopeID: String?
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case registryPayloadTooLarge
        case registryEncodingInvalid
        case registryNestingExceeded
        case tooManyTechniques
        case unsupportedSchemaVersion(Int)
        case emptyID
        case identifierTooLong(String)
        case invalidMeasurement(String)
        case duplicateID(String)
        case invalidContractVersion(String)
        case duplicateRequirement(String, String)
        case tooManyRequirements(String)
        case invalidParameterRange(String, String)
        case duplicateParameter(String, String)
        case tooManyParameters(String)
        case unknownDependency(String, String)
        case unknownFallback(String, String)
        case dependencyCycle(String)
        case fallbackCycle(String)
    }

    /// Portable registry envelope. Static contract data is separate from each runtime environment.
    public struct RegistryDocument: Codable, Sendable {
        public static let currentSchemaVersion = 2

        public let schemaVersion: Int
        public let techniques: [Technique]

        public init(schemaVersion: Int = currentSchemaVersion, techniques: [Technique]) {
            self.schemaVersion = schemaVersion
            self.techniques = techniques
        }
    }

    private let techniques: [String: Technique]

    private static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= maximumIdentifierUTF8Bytes
    }

    private func requestBoundsRejection(requestedID: String, environment: Environment) -> Decision {
        Decision(requestedID: requestedID, selectedID: nil, reason: .noSelectableTechnique,
                 rejections: [.requestExceedsBounds],
                 engineRevision: Self.validIdentifier(environment.engineRevision)
                    ? environment.engineRevision : Self.invalidProvenanceSentinel,
                 workloadID: Self.validIdentifier(environment.workloadID)
                    ? environment.workloadID : Self.invalidProvenanceSentinel,
                 hardwareScopeID: environment.hardwareScopeID.flatMap {
                    Self.validIdentifier($0) ? $0 : nil
                 })
    }

    /// Bounds container depth before Foundation's JSONDecoder sees untrusted input.
    /// Input is validated as UTF-8 by the caller. Brackets inside strings,
    /// including escaped quotes, do not contribute to depth.
    private static func exceedsRegistryJSONNestingDepth(_ data: Data) -> Bool {
        var depth = 0
        var insideString = false
        var escaped = false
        for byte in data {
            if insideString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // backslash
                    escaped = true
                } else if byte == 0x22 { // quote
                    insideString = false
                }
                continue
            }
            switch byte {
            case 0x22: // quote
                insideString = true
            case 0x7B, 0x5B: // { [
                depth += 1
                if depth > maximumRegistryJSONNestingDepth { return true }
            case 0x7D, 0x5D: // } ]
                depth = max(0, depth - 1)
            default:
                break
            }
        }
        return false
    }

    /// Decodes a bounded JSON registry and validates its schema, references, and graph structure.
    public static func loadRegistry(from data: Data) throws -> TechniqueCatalog {
        guard data.count <= maximumRegistryJSONBytes else { throw ValidationError.registryPayloadTooLarge }
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            throw ValidationError.registryEncodingInvalid
        }
        guard !exceedsRegistryJSONNestingDepth(data) else { throw ValidationError.registryNestingExceeded }
        let document = try JSONDecoder().decode(RegistryDocument.self, from: data)
        return try TechniqueCatalog(document: document)
    }

    public init(_ techniques: [Technique]) throws {
        guard techniques.count <= Self.maximumTechniqueCount else { throw ValidationError.tooManyTechniques }
        var byID: [String: Technique] = [:]
        for technique in techniques {
            guard !technique.id.isEmpty else { throw ValidationError.emptyID }
            guard Self.validIdentifier(technique.id) else { throw ValidationError.identifierTooLong(technique.id) }
            guard technique.contractVersion == Technique.currentContractVersion else {
                throw ValidationError.invalidContractVersion(technique.id)
            }
            guard byID[technique.id] == nil else { throw ValidationError.duplicateID(technique.id) }
            byID[technique.id] = technique
        }

        for technique in techniques {
            if let evidence = technique.qualificationEvidence,
               !Self.validIdentifier(evidence.engineRevision) || !Self.validIdentifier(evidence.workloadID)
                || !Self.validIdentifier(evidence.hardwareScopeID)
                || !evidence.cost.isFinite || evidence.cost < 0
                || !evidence.benefit.isFinite || evidence.benefit < 0 {
                throw ValidationError.invalidMeasurement(technique.id)
            }
            for (name, values) in [
                ("API", technique.requiredAPIs),
                ("device feature", technique.requiredDeviceFeatures),
                ("resource", technique.requiredResources),
                ("dependency", technique.dependencies)
            ] {
                guard values.count <= Self.maximumRequirementsPerTechnique else {
                    throw ValidationError.tooManyRequirements(technique.id)
                }
                guard Set(values).count == values.count, values.allSatisfy({ !$0.isEmpty }) else {
                    throw ValidationError.duplicateRequirement(technique.id, name)
                }
                if let oversized = values.first(where: { !Self.validIdentifier($0) }) {
                    throw ValidationError.identifierTooLong(oversized)
                }
            }
            guard technique.parameterRanges.count <= Self.maximumParametersPerTechnique else {
                throw ValidationError.tooManyParameters(technique.id)
            }
            var parameterNames = Set<String>()
            for range in technique.parameterRanges {
                guard Self.validIdentifier(range.name) else {
                    throw ValidationError.identifierTooLong(range.name)
                }
                guard range.isValid else {
                    throw ValidationError.invalidParameterRange(technique.id, range.name)
                }
                guard parameterNames.insert(range.name).inserted else {
                    throw ValidationError.duplicateParameter(technique.id, range.name)
                }
            }
            for dependency in technique.dependencies where byID[dependency] == nil {
                throw ValidationError.unknownDependency(technique.id, dependency)
            }
            if let fallbackID = technique.fallbackID, byID[fallbackID] == nil {
                throw ValidationError.unknownFallback(technique.id, fallbackID)
            }
            if let fallbackID = technique.fallbackID, !Self.validIdentifier(fallbackID) {
                throw ValidationError.identifierTooLong(fallbackID)
            }
        }

        var visiting = Set<String>()
        var visited = Set<String>()
        func visit(_ id: String) throws {
            if visited.contains(id) { return }
            guard visiting.insert(id).inserted else { throw ValidationError.dependencyCycle(id) }
            for dependency in byID[id]?.dependencies ?? [] { try visit(dependency) }
            visiting.remove(id)
            visited.insert(id)
        }
        for id in byID.keys { try visit(id) }

        visiting.removeAll(keepingCapacity: true)
        visited.removeAll(keepingCapacity: true)
        func visitFallback(_ id: String) throws {
            if visited.contains(id) { return }
            guard visiting.insert(id).inserted else { throw ValidationError.fallbackCycle(id) }
            if let fallback = byID[id]?.fallbackID { try visitFallback(fallback) }
            visiting.remove(id)
            visited.insert(id)
        }
        for id in byID.keys { try visitFallback(id) }
        self.techniques = byID
    }

    public init(document: RegistryDocument) throws {
        guard document.schemaVersion == RegistryDocument.currentSchemaVersion else {
            throw ValidationError.unsupportedSchemaVersion(document.schemaVersion)
        }
        try self.init(document.techniques)
    }

    /// Tries requested techniques in order, following each declared fallback before moving on.
    /// Unknown, failed, unsupported, missing, and stale facts never silently enable a path.
    public func select(preferences: [String], parameters: [String: Double] = [:],
                       explicitOptIn: Set<String> = [], environment: Environment) -> Decision {
        let requestedID = preferences.first.flatMap { Self.validIdentifier($0) ? $0 : nil } ?? ""
        if preferences.count > Self.maximumPreferenceCount
            || parameters.count > Self.maximumSelectionParameterCount
            || explicitOptIn.count > Self.maximumPreferenceCount
            || preferences.contains(where: { !Self.validIdentifier($0) })
            || explicitOptIn.contains(where: { !Self.validIdentifier($0) })
            || parameters.keys.contains(where: { !Self.validIdentifier($0) })
            || !Self.validIdentifier(environment.engineRevision)
            || !Self.validIdentifier(environment.workloadID) {
            return requestBoundsRejection(requestedID: requestedID, environment: environment)
        }
        if let hardwareScopeID = environment.hardwareScopeID, !Self.validIdentifier(hardwareScopeID) {
            return requestBoundsRejection(requestedID: requestedID, environment: environment)
        }
        var rejections: [Rejection] = []
        var attempted = Set<String>()
        var dependencySelectability: [String: Bool] = [:]

        // A legacy caller may supply individually queried feature facts
        // without an aggregate device state. Explicit device failure or
        // absence, however, must override otherwise positive feature data.
        // CPU-only techniques declare no device features and stay eligible.
        func deviceFact(_ feature: String) -> Fact {
            switch environment.deviceAvailability {
            case .unavailable, .failed, .unsupported:
                return environment.deviceAvailability
            case .available, .supported, .unknown:
                return environment.deviceSupport[feature] ?? .unknown
            }
        }

        // The validated registry is a DAG. Memoizing each node keeps a shared dependency graph
        // within O(nodes + edges) work instead of re-traversing every path through the DAG.
        func isSelectable(_ id: String) -> Bool {
            if let cached = dependencySelectability[id] { return cached }
            guard let technique = techniques[id],
                  technique.qualification == .qualified
                    || (technique.qualification == .experimental && explicitOptIn.contains(id)) else {
                dependencySelectability[id] = false
                return false
            }
            if technique.qualification == .qualified {
                guard let evidence = technique.qualificationEvidence,
                      evidence.engineRevision == environment.engineRevision,
                      evidence.workloadID == environment.workloadID,
                      evidence.hardwareScopeID == environment.hardwareScopeID else {
                    dependencySelectability[id] = false
                    return false
                }
            }
            guard technique.requiredAPIs.allSatisfy({ environment.apiAvailability[$0] == .available }),
                  technique.requiredDeviceFeatures.allSatisfy({ deviceFact($0) == .supported }),
                  technique.requiredResources.allSatisfy({ environment.resourceAvailability[$0] == .available }) else {
                dependencySelectability[id] = false
                return false
            }
            for (name, value) in parameters {
                // Parameters belong to the selected technique. A dependency only constrains a
                // supplied parameter when it declares the same parameter in its own contract.
                guard let range = technique.parameterRanges.first(where: { $0.name == name }) else {
                    continue
                }
                guard value.isFinite, value >= range.minimum, value <= range.maximum else {
                    dependencySelectability[id] = false
                    return false
                }
            }
            let selectable = technique.dependencies.allSatisfy(isSelectable)
            dependencySelectability[id] = selectable
            return selectable
        }

        func attempt(_ id: String, viaFallback: Bool) -> (id: String, viaFallback: Bool)? {
            guard attempted.insert(id).inserted else { return nil }
            guard let technique = techniques[id] else {
                rejections.append(.unknownTechnique(id))
                return nil
            }
            if technique.qualification == .planned {
                rejections.append(.qualificationNotSelectable(id))
                return technique.fallbackID.flatMap { attempt($0, viaFallback: true) }
            }
            if technique.qualification == .experimental && !explicitOptIn.contains(id) {
                rejections.append(.experimentalOptInRequired(id))
                return technique.fallbackID.flatMap { attempt($0, viaFallback: true) }
            }
            if technique.qualification == .qualified {
                guard let evidence = technique.qualificationEvidence,
                      evidence.engineRevision == environment.engineRevision,
                      evidence.workloadID == environment.workloadID,
                      evidence.hardwareScopeID == environment.hardwareScopeID else {
                    rejections.append(.missingOrStaleEvidence(id))
                    return technique.fallbackID.flatMap { attempt($0, viaFallback: true) }
                }
            }
            for api in technique.requiredAPIs where environment.apiAvailability[api] != .available {
                rejections.append(.unmetAPI(api, environment.apiAvailability[api] ?? .unknown))
                return technique.fallbackID.flatMap { attempt($0, viaFallback: true) }
            }
            for feature in technique.requiredDeviceFeatures where deviceFact(feature) != .supported {
                rejections.append(.unmetDeviceFeature(feature, deviceFact(feature)))
                return technique.fallbackID.flatMap { attempt($0, viaFallback: true) }
            }
            for resource in technique.requiredResources where environment.resourceAvailability[resource] != .available {
                let availability = environment.resourceAvailability[resource] ?? .unknown
                rejections.append(.unavailableResource(resource, availability))
                return technique.fallbackID.flatMap { attempt($0, viaFallback: true) }
            }
            for dependency in technique.dependencies where !isSelectable(dependency) {
                rejections.append(.unmetDependency(dependency))
                return technique.fallbackID.flatMap { attempt($0, viaFallback: true) }
            }
            for (name, value) in parameters {
                guard value.isFinite,
                      let range = technique.parameterRanges.first(where: { $0.name == name }),
                      value >= range.minimum, value <= range.maximum else {
                    rejections.append(.invalidParameter(name))
                    return technique.fallbackID.flatMap { attempt($0, viaFallback: true) }
                }
            }
            return (id, viaFallback)
        }

        for id in preferences {
            if let selected = attempt(id, viaFallback: false) {
                let reason: DecisionReason = selected.id == requestedID
                    ? .preferredTechniqueAvailable
                    : (selected.viaFallback ? .declaredFallbackSelected : .preferredAlternativeSelected)
                return Decision(requestedID: requestedID, selectedID: selected.id,
                                reason: reason,
                                rejections: rejections, engineRevision: environment.engineRevision,
                                workloadID: environment.workloadID, hardwareScopeID: environment.hardwareScopeID)
            }
        }
        return Decision(requestedID: requestedID, selectedID: nil, reason: .noSelectableTechnique,
                        rejections: rejections, engineRevision: environment.engineRevision,
                        workloadID: environment.workloadID, hardwareScopeID: environment.hardwareScopeID)
    }
}
