import AegisCore

/// Immutable, bounded selection of game-owned connected lighting regions.
/// Each scene submission resolves its current region against this generation;
/// no previously chosen coefficients survive an unload or a generation change.
public struct ConnectedDiffuseProbeSet: Sendable {
    public static let maximumRegions = 64
    public static let maximumCoefficientBytes = 16 * 1_024 * 1_024

    public struct Region: Sendable {
        public let identifier: SceneRenderIdentifier
        public let volume: DiffuseIrradianceVolume
        public init(identifier: SceneRenderIdentifier, volume: DiffuseIrradianceVolume) {
            self.identifier = identifier
            self.volume = volume
        }
    }

    /// A game explicitly declares traversable lighting connections. Overlapping
    /// volume extents alone never authorize interpolation across a wall.
    public struct Connection: Hashable, Sendable {
        public let first, second: SceneRenderIdentifier
        public init?(_ first: SceneRenderIdentifier, _ second: SceneRenderIdentifier) {
            guard first != second else { return nil }
            if first.rawValue < second.rawValue {
                self.first = first; self.second = second
            } else {
                self.first = second; self.second = first
            }
        }
    }

    public enum Selection: Sendable {
        case region(SceneRenderIdentifier)
        case transition(from: SceneRenderIdentifier, to: SceneRenderIdentifier, weight: Float)
    }

    public enum Source: Equatable, Sendable {
        case region(SceneRenderIdentifier)
        case blended
        case fallback
    }

    public struct Resolution: Sendable {
        public let view: SceneRenderView
        public let source: Source
    }

    public let generation: UInt64
    public let logicalCoefficientBytes: Int
    private let regions: [SceneRenderIdentifier: DiffuseIrradianceVolume]
    private let connections: Set<Connection>
    private let fallback: SceneDiffuseIrradianceProbe?

    /// Coefficient budget includes the optional fallback payload. Container
    /// overhead and previous generations held externally are caller-owned.
    public init?(generation: UInt64, regions: [Region], connections: [Connection],
                 coefficientBudgetBytes: Int, fallback: SceneDiffuseIrradianceProbe? = nil) {
        guard generation > 0, regions.count <= Self.maximumRegions,
              connections.count <= Self.maximumRegions * 4,
              (0...Self.maximumCoefficientBytes).contains(coefficientBudgetBytes) else { return nil }

        var map: [SceneRenderIdentifier: DiffuseIrradianceVolume] = [:]
        var bytes = fallback == nil ? 0 : SceneDiffuseIrradianceProbe.logicalCoefficientBytes
        guard bytes <= coefficientBudgetBytes else { return nil }
        for region in regions {
            guard map[region.identifier] == nil,
                  region.volume.logicalCoefficientBytes <= coefficientBudgetBytes - bytes else { return nil }
            bytes += region.volume.logicalCoefficientBytes
            map[region.identifier] = region.volume
        }
        var edges: Set<Connection> = []
        for connection in connections {
            // A connection may refer to an unloaded region; resolution still
            // requires both volumes and an in-bounds sample before blending.
            guard edges.insert(connection).inserted else { return nil }
        }
        self.generation = generation
        self.regions = map
        self.connections = edges
        self.logicalCoefficientBytes = bytes
        self.fallback = fallback
    }

    /// Samples at most two volumes (16 grid neighbours). Unknown, stale or
    /// invalid requests clear the view's old sample to the explicit fallback
    /// (nil selects the existing ambient path). A valid transition with an
    /// unavailable destination retains the current region, never an unrelated
    /// region. The receiver and generation are chosen anew on each submission.
    public func resolve(view: SceneRenderView, receiver: WorldPosition, generation: UInt64,
                        selection: Selection) -> Resolution? {
        func sample(_ id: SceneRenderIdentifier) -> SceneDiffuseIrradianceProbe? {
            regions[id]?.sample(at: receiver)?.sceneDiffuseIrradiance
        }
        func output(_ probe: SceneDiffuseIrradianceProbe?, source: Source) -> Resolution? {
            guard let copied = SceneRenderView(identifier: view.identifier,
                previousCameraPose: view.previousCameraPose, currentCameraPose: view.currentCameraPose,
                projection: view.projection, worldOrigin: view.worldOrigin,
                maximumAxisOffsetMeters: view.maximumAxisOffsetMeters, visibilityMask: view.visibilityMask,
                directionalLight: view.directionalLight, diffuseIrradianceProbe: probe) else { return nil }
            return Resolution(view: copied.withSpecularResponse(view.specularResponse), source: source)
        }
        func base(_ id: SceneRenderIdentifier) -> Resolution? {
            guard let probe = sample(id) else { return output(fallback, source: .fallback) }
            return output(probe, source: .region(id))
        }
        guard generation == self.generation else { return output(fallback, source: .fallback) }
        switch selection {
        case .region(let id):
            return base(id)
        case .transition(let from, let to, let weight):
            guard weight.isFinite, (0...1).contains(weight),
                  let edge = Connection(from, to), connections.contains(edge) else {
                return output(fallback, source: .fallback)
            }
            if weight == 0 { return base(from) }
            if weight == 1 { return base(to) }
            guard let first = sample(from) else { return output(fallback, source: .fallback) }
            guard let second = sample(to),
                  let blended = first.interpolated(to: second, weight: weight) else {
                return output(first, source: .region(from))
            }
            return output(blended, source: .blended)
        }
    }
}
