/// Recommends only game-authored profiles with measurements from the caller's
/// declared workload and hardware scope. It never applies a profile.
public struct QualityProfileAdvisor: Sendable {
    public enum Reconstruction: Sendable {
        case native, spatial, temporal
    }

    public enum Thermal: Int, Sendable {
        case nominal, fair, serious, critical
    }

    public struct Size: Equatable, Sendable {
        public let width: Int
        public let height: Int

        public init?(width: Int, height: Int) {
            guard width > 0, height > 0, width <= Int.max / height else { return nil }
            self.width = width
            self.height = height
        }
    }

    public struct Profile: Sendable {
        public let id: UInt32
        public let qualityRank: Int
        public let requestedFPS: Int
        public let output: Size
        public let internalSize: Size
        public let reconstruction: Reconstruction

        public init(id: UInt32, qualityRank: Int, requestedFPS: Int, output: Size, internalSize: Size,
                    reconstruction: Reconstruction) {
            self.id = id
            self.qualityRank = qualityRank
            self.requestedFPS = requestedFPS
            self.output = output
            self.internalSize = internalSize
            self.reconstruction = reconstruction
        }
    }

    public struct Evidence: Sendable {
        public let scopeID: UInt64
        public let profile: Profile
        public let thermal: Thermal
        public let presentedIntervalP95MS: Double
        public let gpuFrameP95MS: Double
        public let peakPhysicalBytes: UInt64
        public let peakGPUBytes: UInt64

        public init(scopeID: UInt64, profile: Profile, thermal: Thermal, presentedIntervalP95MS: Double,
                    gpuFrameP95MS: Double, peakPhysicalBytes: UInt64, peakGPUBytes: UInt64) {
            self.scopeID = scopeID
            self.profile = profile
            self.thermal = thermal
            self.presentedIntervalP95MS = presentedIntervalP95MS
            self.gpuFrameP95MS = gpuFrameP95MS
            self.peakPhysicalBytes = peakPhysicalBytes
            self.peakGPUBytes = peakGPUBytes
        }
    }

    public struct Device: Sendable {
        public let advertisedMaximumFPS: Int
        /// Optional active display mode ceiling, independent of the advertised maximum.
        public let activeRefreshHz: Double?
        public let physicalBudgetBytes: UInt64
        public let gpuBudgetBytes: UInt64
        public let supportsSpatial: Bool
        public let supportsTemporal: Bool
        public let thermal: Thermal

        public init?(advertisedMaximumFPS: Int, physicalBudgetBytes: UInt64, gpuBudgetBytes: UInt64,
                     supportsSpatial: Bool, supportsTemporal: Bool, thermal: Thermal) {
            self.init(advertisedMaximumFPS: advertisedMaximumFPS, activeRefreshHz: nil,
                      physicalBudgetBytes: physicalBudgetBytes, gpuBudgetBytes: gpuBudgetBytes,
                      supportsSpatial: supportsSpatial, supportsTemporal: supportsTemporal, thermal: thermal)
        }

        public init?(advertisedMaximumFPS: Int, activeRefreshHz: Double?,
                     physicalBudgetBytes: UInt64, gpuBudgetBytes: UInt64,
                     supportsSpatial: Bool, supportsTemporal: Bool, thermal: Thermal) {
            if let activeRefreshHz, !activeRefreshHz.isFinite || activeRefreshHz <= 0 { return nil }
            self.activeRefreshHz = activeRefreshHz
            guard advertisedMaximumFPS > 0, physicalBudgetBytes > 0, gpuBudgetBytes > 0 else { return nil }
            self.advertisedMaximumFPS = advertisedMaximumFPS
            self.physicalBudgetBytes = physicalBudgetBytes
            self.gpuBudgetBytes = gpuBudgetBytes
            self.supportsSpatial = supportsSpatial
            self.supportsTemporal = supportsTemporal
            self.thermal = thermal
        }

        public func supportsFrameRate(_ rate: Int) -> Bool {
            rate > 0 && rate <= advertisedMaximumFPS && (activeRefreshHz.map { Double(rate) <= $0 } ?? true)
        }
    }

    public enum Rejection: Equatable, Sendable {
        case wrongEvidenceScope, malformedEvidence, insufficientQuality, wrongOutputSize
        case displayRate, unavailableReconstruction, insufficientThermalEvidence
        case exceededPhysicalBudget, exceededGPUBudget, exceededFrameBudget
    }

    private let scopeID: UInt64
    private let output: Size
    private let minimumQualityRank: Int
    private let minimumFPS: Int
    private let device: Device

    /// The game identifies comparable evidence from the same build, route and hardware configuration.
    public init?(scopeID: UInt64, output: Size, minimumQualityRank: Int, minimumFPS: Int, device: Device) {
        guard minimumQualityRank >= 0, minimumFPS > 0 else { return nil }
        self.scopeID = scopeID
        self.output = output
        self.minimumQualityRank = minimumQualityRank
        self.minimumFPS = minimumFPS
        self.device = device
    }

    /// Nil means the measured candidate meets all declared diagnostic gates.
    public func rejection(for evidence: Evidence) -> Rejection? {
        let profile = evidence.profile
        guard evidence.scopeID == scopeID else { return .wrongEvidenceScope }
        guard profile.requestedFPS > 0, profile.qualityRank >= 0,
              evidence.presentedIntervalP95MS.isFinite, evidence.presentedIntervalP95MS > 0,
              evidence.gpuFrameP95MS.isFinite, evidence.gpuFrameP95MS > 0,
              evidence.peakPhysicalBytes > 0, evidence.peakGPUBytes > 0,
              profile.internalSize.width <= profile.output.width,
              profile.internalSize.height <= profile.output.height else { return .malformedEvidence }
        guard profile.qualityRank >= minimumQualityRank else { return .insufficientQuality }
        guard profile.output == output else { return .wrongOutputSize }
        guard profile.requestedFPS >= minimumFPS, device.supportsFrameRate(profile.requestedFPS)
        else { return .displayRate }
        switch profile.reconstruction {
        case .native:
            guard profile.internalSize == profile.output else { return .malformedEvidence }
        case .spatial:
            guard device.supportsSpatial else { return .unavailableReconstruction }
        case .temporal:
            guard device.supportsTemporal else { return .unavailableReconstruction }
        }
        guard evidence.thermal.rawValue >= device.thermal.rawValue else { return .insufficientThermalEvidence }
        guard evidence.peakPhysicalBytes <= device.physicalBudgetBytes else { return .exceededPhysicalBudget }
        guard evidence.peakGPUBytes <= device.gpuBudgetBytes else { return .exceededGPUBudget }
        let budget = 1_000 / Double(profile.requestedFPS)
        guard evidence.presentedIntervalP95MS <= budget, evidence.gpuFrameP95MS <= budget
        else { return .exceededFrameBudget }
        return nil
    }

    /// Candidates are ordered by the game's preference. No lower-quality profile is synthesized.
    public func recommend(in candidates: [Evidence], maximumCandidates: Int) -> Profile? {
        guard maximumCandidates > 0, candidates.count <= maximumCandidates else { return nil }
        return candidates.first { rejection(for: $0) == nil }?.profile
    }
}
