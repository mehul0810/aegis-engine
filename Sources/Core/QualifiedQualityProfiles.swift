/// Joins the existing measured-profile advisor, technique catalog and render
/// transition coordinator. No hardware queries, allocations or automatic
/// renderer rewrites occur here; the serial renderer owner applies an accepted
/// setting and keeps its previous generation until commit.
public struct QualifiedQualityProfiles: Sendable {
    public struct Candidate: Sendable {
        public let evidence: QualityProfileAdvisor.Evidence
        public let techniqueID: String
        public let parameters: [String: Double]
        public let engineRevision, workloadID, hardwareScopeID: String

        public init(evidence: QualityProfileAdvisor.Evidence, techniqueID: String,
                    parameters: [String: Double] = [:], engineRevision: String,
                    workloadID: String, hardwareScopeID: String) {
            self.evidence = evidence
            self.techniqueID = techniqueID
            self.parameters = parameters
            self.engineRevision = engineRevision
            self.workloadID = workloadID
            self.hardwareScopeID = hardwareScopeID
        }
    }

    public enum Mode: Sendable {
        case fixed(profileID: UInt32)
        case adaptive
    }

    public struct Selection: Sendable {
        public let profile: QualityProfileAdvisor.Profile
        public let technique: TechniqueCatalog.Decision
        fileprivate let candidate: Candidate
    }

    private let candidates: [Candidate]
    public let mode: Mode
    public static let maximumCandidates = 64

    public init?(candidates: [Candidate], mode: Mode) {
        guard (1...Self.maximumCandidates).contains(candidates.count) else { return nil }
        var ids = Set<UInt32>(), ranks = Set<Int>()
        for row in candidates {
            let profile = row.evidence.profile
            guard ids.insert(profile.id).inserted, ranks.insert(profile.qualityRank).inserted,
                  (0...64).contains(profile.qualityRank),
                  row.parameters.count <= TechniqueCatalog.maximumSelectionParameterCount,
                  row.parameters.values.allSatisfy(\.isFinite),
                  [row.techniqueID, row.engineRevision, row.workloadID, row.hardwareScopeID].allSatisfy({
                      (1...TechniqueCatalog.maximumIdentifierUTF8Bytes).contains($0.utf8.prefix(
                          TechniqueCatalog.maximumIdentifierUTF8Bytes + 1).count)
                  }) else { return nil }
        }
        if case let .fixed(id) = mode, !ids.contains(id) { return nil }
        self.candidates = candidates.withUnsafeBufferPointer { Array($0) }
        self.mode = mode
    }

    private func evaluate(_ candidate: Candidate, advisor: QualityProfileAdvisor, catalog: TechniqueCatalog,
                          environment: TechniqueCatalog.Environment) -> Selection? {
        guard environment.engineRevision == candidate.engineRevision,
              environment.workloadID == candidate.workloadID,
              environment.hardwareScopeID == candidate.hardwareScopeID,
              advisor.rejection(for: candidate.evidence) == nil else { return nil }
        let selected = catalog.select(preferences: [candidate.techniqueID], parameters: candidate.parameters,
                                      environment: environment)
        // Never relabel a measured profile with a declared fallback technique.
        // A fallback requires its own qualified measurement and candidate row.
        guard selected.selectedID == candidate.techniqueID else { return nil }
        return .init(profile: candidate.evidence.profile, technique: selected, candidate: candidate)
    }

    /// Caller orders measured alternatives by preference. Fixed mode has no
    /// implicit substitution; a stale or unsupported fixed profile returns nil.
    public func initial(advisor: QualityProfileAdvisor, catalog: TechniqueCatalog,
                        environment: TechniqueCatalog.Environment) -> Selection? {
        for candidate in candidates {
            if case let .fixed(id) = mode, candidate.evidence.profile.id != id { continue }
            if let selected = evaluate(candidate, advisor: advisor, catalog: catalog, environment: environment) {
                return selected
            }
        }
        return nil
    }

    private static func sameProfile(_ lhs: QualityProfileAdvisor.Profile, _ rhs: QualityProfileAdvisor.Profile) -> Bool {
        lhs.id == rhs.id && lhs.qualityRank == rhs.qualityRank && lhs.requestedFPS == rhs.requestedFPS &&
            lhs.output == rhs.output && lhs.internalSize == rhs.internalSize && lhs.reconstruction == rhs.reconstruction
    }

    /// Maps an existing shared-policy offer to its exact measured target.
    /// No arbitrary rank interpolation or experimental opt-in is performed.
    public func target(for offer: OptionalWorkOrchestrator.Coordinator.RenderOffer,
                       from current: Selection, advisor: QualityProfileAdvisor, catalog: TechniqueCatalog,
                       environment: TechniqueCatalog.Environment) -> Selection? {
        guard case .adaptive = mode, offer.fromRank == current.profile.qualityRank,
              let active = candidates.first(where: { $0.evidence.profile.id == current.profile.id }),
              Self.sameProfile(active.evidence.profile, current.profile),
              active.techniqueID == current.technique.selectedID,
              let candidate = candidates.first(where: { $0.evidence.profile.qualityRank == offer.toRank }) else { return nil }
        return evaluate(candidate, advisor: advisor, catalog: catalog, environment: environment)
    }

    /// The renderer must own an actual overlap reservation before beginning.
    /// The coordinator enforces offer provenance, freshness and exclusivity.
    public func begin(for offer: OptionalWorkOrchestrator.Coordinator.RenderOffer, from current: Selection,
                      advisor: QualityProfileAdvisor, catalog: TechniqueCatalog,
                      environment: TechniqueCatalog.Environment,
                      coordinator: inout OptionalWorkOrchestrator.Coordinator,
                      reservedOverlapBytes: UInt64, at now: UInt64) -> Transition? {
        guard let target = target(for: offer, from: current, advisor: advisor, catalog: catalog,
                                  environment: environment),
              coordinator.beginRenderTransition(offer, reservedOverlapBytes: reservedOverlapBytes, at: now)
        else { return nil }
        return Transition(offer: offer, target: target)
    }

    public struct Transition: Sendable {
        public let offer: OptionalWorkOrchestrator.Coordinator.RenderOffer
        public let target: Selection
        fileprivate init(offer: OptionalWorkOrchestrator.Coordinator.RenderOffer, target: Selection) {
            self.offer = offer; self.target = target
        }
    }

    /// Re-check the exact profile and technique at publication. An invalidated
    /// offer, unavailable feature, changed evidence or failed allocation keeps
    /// the caller's previous generation; do not apply a fallback secretly.
    public func finish(_ transition: Transition, succeeded: Bool, advisor: QualityProfileAdvisor,
                       catalog: TechniqueCatalog, environment: TechniqueCatalog.Environment,
                       coordinator: inout OptionalWorkOrchestrator.Coordinator, at now: UInt64) -> Selection? {
        // Revalidate the immutable candidate captured at begin, not a new
        // row with the same numeric ID and different renderer settings.
        let selected = evaluate(transition.target.candidate, advisor: advisor, catalog: catalog, environment: environment)
        let valid = selected?.profile.qualityRank == transition.offer.toRank &&
            selected?.technique.selectedID == transition.target.technique.selectedID &&
            selected?.technique.engineRevision == transition.target.technique.engineRevision &&
            selected?.technique.workloadID == transition.target.technique.workloadID &&
            selected?.technique.hardwareScopeID == transition.target.technique.hardwareScopeID
        guard let rank = coordinator.finishRenderTransition(transition.offer,
            succeeded: succeeded && valid, at: now), rank == transition.offer.toRank, valid else { return nil }
        return selected
    }
}
