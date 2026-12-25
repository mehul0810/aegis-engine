/// Resident-sample selection for already accepted SurfaceStep cues. This
/// controls playback metadata only: no clip generation, I/O or mixing.
/// Games supply authored sample identifiers and decide when buffers are resident.
public struct SurfaceStepSoundCatalog: Sendable {
    public enum Moisture: Hashable, Sendable { case dry, wet }

    /// Four is the existing SurfaceStep cue variation domain. Preserve the
    /// authored order; reject duplicate IDs inside a set.
    public struct Variants: Sendable {
        fileprivate let ids: [UInt64]

        public init?(sampleIDs: [UInt64]) {
            guard (1...4).contains(sampleIDs.count), Set(sampleIDs).count == sampleIDs.count else { return nil }
            ids = sampleIDs.withUnsafeBufferPointer { Array($0) }
        }

        fileprivate func choose(variant: Int, excluding: UInt64? = nil,
                                isResident: (UInt64) -> Bool) -> UInt64? {
            let start = variant % ids.count
            for i in 0..<ids.count {
                let id = ids[(start + i) % ids.count]
                if id != excluding && isResident(id) { return id }
            }
            return nil
        }
    }

    fileprivate struct Key: Hashable, Sendable {
        let material: SurfaceStep.Material
        let action: SurfaceStep.Action
        let footwear: SurfaceStep.Footwear
        let moisture: Moisture
    }

    fileprivate struct RustleKey: Hashable, Sendable {
        let action: SurfaceStep.Action
        let footwear: SurfaceStep.Footwear
    }

    public struct Rule: Sendable {
        fileprivate let key: Key
        fileprivate let samples: Variants

        public init(material: SurfaceStep.Material, action: SurfaceStep.Action,
                    footwear: SurfaceStep.Footwear, moisture: Moisture, samples: Variants) {
            key = .init(material: material, action: action, footwear: footwear, moisture: moisture)
            self.samples = samples
        }
    }

    public struct RustleRule: Sendable {
        fileprivate let key: RustleKey
        fileprivate let samples: Variants

        public init(action: SurfaceStep.Action, footwear: SurfaceStep.Footwear, samples: Variants) {
            key = .init(action: action, footwear: footwear)
            self.samples = samples
        }
    }

    public enum Match: Equatable, Sendable {
        case exact
        case dryFallback
        case defaultFallback
        case silent
    }

    public struct Sound: Equatable, Sendable {
        public let sampleID: UInt64
        public let level: Float
        public let pitch: Float

        public func spatial(at localPosition: SIMD3<Float>, listener: SIMD3<Float>,
                            listenerRight: SIMD3<Float>, obstruction: Float = 0) -> SpatialAudioCue? {
            SpatialAudioCue(offset: localPosition - listener, listenerRight: listenerRight,
                            obstruction: obstruction, level: level, pitch: pitch)
        }
    }

    public struct Selection: Equatable, Sendable {
        public let contactID: UInt64
        public let center: SIMD2<Float>
        public let moisture: Moisture
        public let match: Match
        public let impact: Sound?
        /// Optional, lower-priority secondary cue. Never substitute it for an impact.
        public let rustle: Sound?
    }

    private let impacts: [Key: Variants]
    private let rustles: [RustleKey: Variants]
    private let defaultImpact: Variants?
    public let wetThreshold: Float

    /// Product of the existing 3 surfaces, 4 actions, 2 footwear types and
    /// 2 moisture classes bounds all authored impact rules at 48. Secondary
    /// mappings are separately capped at 8. Refuse duplicate rules rather
    /// than silently choosing one based on source file order.
    public init?(rules: [Rule], rustleRules: [RustleRule] = [], defaultImpact: Variants? = nil,
                 wetThreshold: Float) {
        guard wetThreshold.isFinite, wetThreshold > 0, wetThreshold <= 1,
              rules.count <= 48, rustleRules.count <= 8,
              !rules.isEmpty || defaultImpact != nil else { return nil }
        var impacts: [Key: Variants] = [:]
        for rule in rules {
            guard impacts.updateValue(rule.samples, forKey: rule.key) == nil else { return nil }
        }
        var rustles: [RustleKey: Variants] = [:]
        for rule in rustleRules {
            guard rustles.updateValue(rule.samples, forKey: rule.key) == nil else { return nil }
        }
        self.impacts = impacts
        self.rustles = rustles
        self.defaultImpact = defaultImpact
        self.wetThreshold = wetThreshold
    }

    fileprivate func select(_ cue: SurfaceStep.Cue, allowRustle: Bool,
                            isResident: (UInt64) -> Bool) -> Selection {
        let moisture: Moisture = cue.wetness >= wetThreshold ? .wet : .dry
        let exact = Key(material: cue.material, action: cue.action, footwear: cue.footwear, moisture: moisture)
        let dry = Key(material: cue.material, action: cue.action, footwear: cue.footwear, moisture: .dry)
        let variant = cue.variant
        var sampleID = impacts[exact]?.choose(variant: variant, isResident: isResident)
        var match: Match = sampleID == nil ? .silent : .exact
        if sampleID == nil, moisture == .wet {
            sampleID = impacts[dry]?.choose(variant: variant, isResident: isResident)
            if sampleID != nil { match = .dryFallback }
        }
        if sampleID == nil {
            sampleID = defaultImpact?.choose(variant: variant, isResident: isResident)
            if sampleID != nil { match = .defaultFallback }
        }
        let impact = sampleID.map { Sound(sampleID: $0, level: cue.gain, pitch: cue.pitch) }
        let rustleKey = RustleKey(action: cue.action, footwear: cue.footwear)
        // No secondary playback if the primary impact is absent or the
        // caller reserved its voices for more important sounds.
        let rustle: Sound?
        if let primary = sampleID, allowRustle, cue.rustle > 0,
           let id = rustles[rustleKey]?.choose(variant: variant, excluding: primary, isResident: isResident) {
            rustle = Sound(sampleID: id, level: cue.rustle, pitch: 1)
        } else { rustle = nil }

        return Selection(contactID: cue.id, center: cue.center, moisture: moisture,
                         match: match, impact: impact, rustle: rustle)
    }
}

/// Keep one cursor per confirmed contact source lifetime. Event dispatch may
/// retry or replay an already presented cue; never play that strike twice.
/// A missing/invalid sample is consumed as silence rather than queued for
/// a later unexpected impact. Reset only at the source's actual new lifetime.
public struct SurfaceStepSoundCursor: Sendable {
    public private(set) var lastContactID: UInt64?

    public init() {}

    public mutating func select(_ cue: SurfaceStep.Cue, catalog: SurfaceStepSoundCatalog,
                                allowRustle: Bool = true,
                                isResident: (UInt64) -> Bool) -> SurfaceStepSoundCatalog.Selection? {
        guard lastContactID.map({ cue.id > $0 }) ?? true,
              (0...3).contains(cue.variant), (0...1).contains(cue.wetness),
              (0...1).contains(cue.gain), (0.5...2).contains(cue.pitch),
              (0...1).contains(cue.rustle), cue.center.x.isFinite, cue.center.y.isFinite
        else { return nil }
        // At most 16 resident/integrity checks (three impact sets and one
        // rustle set), all on the caller's serial simulation/presentation path.
        // Reject stale cues even if the catalog was just replaced.
        let selection = catalog.select(cue, allowRustle: allowRustle, isResident: isResident)
        lastContactID = cue.id
        return selection
    }
}
