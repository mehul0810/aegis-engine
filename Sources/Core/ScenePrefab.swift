import CryptoKit
import Foundation
import simd

/// A static forest. Document instance transforms are interpreted as parent-local,
/// and its views are used only by the existing document validator.
public struct ScenePrefabV1: Equatable, Sendable {
    public enum Failure: Error, Equatable {
        case budget, invalidReference, invalidTransform, cycle, invalidIdentity
    }

    fileprivate static let maximumNodes = 64
    private let nodes: [SceneRenderInstance]
    private let parents: [UInt64: UInt64]
    private let meshes: Set<UInt64>
    public var count: Int { nodes.count }

    /// Parents maps child instance IDs to parent instance IDs. Missing entries are roots.
    public init(document: SceneDocument, parents: [UInt64: UInt64], meshes: Set<UInt64>) throws {
        let source = document.instances
        guard (1...Self.maximumNodes).contains(source.count), parents.count <= source.count,
              (1...256).contains(meshes.count) else { throw Failure.budget }
        let ids = Set(source.map { $0.identifier.rawValue })
        guard !meshes.contains(0), parents.allSatisfy({ ids.contains($0.key) && ids.contains($0.value) }),
              source.allSatisfy({ meshes.contains($0.meshIdentifier.rawValue) }) else { throw Failure.invalidReference }
        guard source.allSatisfy({ $0.identifier.rawValue <= UInt32.max && $0.entityIdentifier.rawValue <= UInt32.max })
        else { throw Failure.invalidIdentity }
        guard source.allSatisfy({ Self.uniform($0.currentPose) }) else { throw Failure.invalidTransform }

        // Iterative topological order. Bound worst-case work to 64 passes of 64 nodes.
        let sorted = source.sorted { $0.identifier.rawValue < $1.identifier.rawValue }
        var emitted = Set<UInt64>()
        var ordered = [SceneRenderInstance]()
        while ordered.count < source.count {
            let before = ordered.count
            for node in sorted {
                let key = node.identifier.rawValue
                if emitted.contains(key) { continue }
                if let parent = parents[key], !emitted.contains(parent) { continue }
                emitted.insert(key)
                ordered.append(node)
            }
            guard ordered.count > before else { throw Failure.cycle }
        }
        nodes = ordered
        self.parents = parents
        self.meshes = meshes
    }

    private static func uniform(_ pose: SceneRenderPose) -> Bool {
        pose.scale.x > 0 && pose.scale.x == pose.scale.y && pose.scale.y == pose.scale.z
    }

    /// Preserve both source namespaces in the low 32 bits. The caller owns copy IDs.
    public func instantiate(copy: UInt32, root: SceneRenderPose,
                            meshOverrides: [UInt64: UInt64] = [:],
                            poseOverrides: [UInt64: SceneRenderPose] = [:]) throws -> [SceneRenderInstance] {
        guard copy != 0 else { throw Failure.invalidIdentity }
        guard Self.uniform(root) else { throw Failure.invalidTransform }
        guard meshOverrides.count <= count, poseOverrides.count <= count else { throw Failure.budget }
        let ids = Set(nodes.map { $0.identifier.rawValue })
        guard meshOverrides.allSatisfy({ ids.contains($0.key) && meshes.contains($0.value) }),
              poseOverrides.keys.allSatisfy(ids.contains) else { throw Failure.invalidReference }
        let prefix = UInt64(copy) << 32
        var world = [UInt64: SceneRenderPose]()
        var instances = [SceneRenderInstance]()
        for node in nodes {
            let key = node.identifier.rawValue
            let local = poseOverrides[key] ?? node.currentPose
            guard Self.uniform(local) else { throw Failure.invalidTransform }
            let parent = parents[key].flatMap { world[$0] } ?? root
            let rotation = simd_normalize(simd_quatd(vector: SIMD4<Double>(parent.orientation.xyzw)))
            let offset = rotation.act(local.position.meters * Double(parent.scale.x))
            let combined = rotation * simd_quatd(vector: SIMD4<Double>(local.orientation.xyzw))
            guard let position = parent.position.offset(by: offset),
                  let orientation = SceneRenderOrientation(xyzw: SIMD4<Float>(combined.vector)),
                  let pose = SceneRenderPose(position: position, orientation: orientation, scale: parent.scale * local.scale)
            else { throw Failure.invalidTransform }
            world[key] = pose
            guard let instanceID = SceneRenderIdentifier(rawValue: prefix | key),
                  let entityID = SceneRenderIdentifier(rawValue: prefix | node.entityIdentifier.rawValue),
                  let meshID = SceneRenderIdentifier(rawValue: meshOverrides[key] ?? node.meshIdentifier.rawValue)
            else { throw Failure.invalidIdentity }
            instances.append(.init(identifier: instanceID, entityIdentifier: entityID, meshIdentifier: meshID,
                                   previousPose: pose, currentPose: pose, visibilityMask: node.visibilityMask))
        }
        return instances
    }
}

/// One immutable placement result. A rebuild never retains an earlier generation.
public struct SeededSceneV1: Sendable {
    public struct Placement: Equatable, Sendable {
        public let copy: UInt32
        public let root: SceneRenderPose
        public let jitterCentimeters: UInt16
        public private(set) var meshOverrides: [UInt64: UInt64] = [:]
        public private(set) var poseOverrides: [UInt64: SceneRenderPose] = [:]

        /// Deterministic integer offsets in X and Z within the caller's radius per axis.
        public init(copy: UInt32, root: SceneRenderPose, jitterCentimeters: UInt16) {
            self.copy = copy
            self.root = root
            self.jitterCentimeters = jitterCentimeters
        }

        /// Keys are source node IDs. The prefab validates references and local
        /// transforms during generation, before any new result is published.
        public init(copy: UInt32, root: SceneRenderPose, jitterCentimeters: UInt16,
                    meshOverrides: [UInt64: UInt64], poseOverrides: [UInt64: SceneRenderPose]) throws {
            guard meshOverrides.count <= ScenePrefabV1.maximumNodes,
                  poseOverrides.count <= ScenePrefabV1.maximumNodes else { throw ScenePrefabV1.Failure.budget }
            self.init(copy: copy, root: root, jitterCentimeters: jitterCentimeters)
            // A placement survives in the reuse table. Avoid retaining a caller's
            // oversized backing storage for a small number of authored entries.
            self.meshOverrides = Dictionary(uniqueKeysWithValues: meshOverrides.map { ($0.key, $0.value) })
            self.poseOverrides = Dictionary(uniqueKeysWithValues: poseOverrides.map { ($0.key, $0.value) })
        }
    }

    public let seed: UInt64
    public let sourceRevision: UInt64
    public let instances: [SceneRenderInstance]
    public let sha256: [UInt8]
    public let rebuiltCopies: Int
    public var logicalInstanceBytes: Int { instances.count * MemoryLayout<SceneRenderInstance>.stride }
    private let prefab: ScenePrefabV1
    private let ranges: [UInt32: (Placement, Range<Int>)]

    /// Reuse requires exact template, source revision, seed and placement equality.
    public init(prefab: ScenePrefabV1, sourceRevision: UInt64, seed: UInt64, placements: [Placement],
                maximumInstances: Int, previous: Self? = nil, cancelled: () -> Bool = { false }) throws {
        guard (0...SceneDocument.maximumInstanceCount).contains(maximumInstances),
              placements.count <= 256, placements.count <= maximumInstances / prefab.count
        else { throw ScenePrefabV1.Failure.budget }
        guard sourceRevision != 0, placements.allSatisfy({ $0.copy != 0 }),
              Set(placements.map(\.copy)).count == placements.count else { throw ScenePrefabV1.Failure.invalidIdentity }
        let reusable = previous?.seed == seed && previous?.sourceRevision == sourceRevision && previous?.prefab == prefab
        var instances = [SceneRenderInstance]()
        var ranges = [UInt32: (Placement, Range<Int>)]()
        var rebuilt = 0
        for placement in placements.sorted(by: { $0.copy < $1.copy }) {
            if cancelled() { throw CancellationError() }
            let start = instances.count
            if reusable, let previous, let (prior, range) = previous.ranges[placement.copy], prior == placement {
                instances.append(contentsOf: previous.instances[range])
            } else {
                let root = placement.root
                let radius = Int(placement.jitterCentimeters)
                var state = seed ^ (UInt64(placement.copy) << 32)
                func sample() -> Double {
                    // SplitMix64, keyed per copy. Input ordering never consumes another copy's stream.
                    state &+= 0x9e3779b97f4a7c15
                    var z = state
                    z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
                    z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
                    let bucket = (z ^ (z >> 31)) % UInt64(2 * radius + 1)
                    return Double(Int(bucket) - radius) / 100
                }
                guard let position = root.position.offset(by: [sample(), 0, sample()]),
                      let shifted = SceneRenderPose(position: position, orientation: root.orientation, scale: root.scale)
                else { throw ScenePrefabV1.Failure.invalidTransform }
                instances += try prefab.instantiate(copy: placement.copy, root: shifted,
                    meshOverrides: placement.meshOverrides, poseOverrides: placement.poseOverrides)
                rebuilt += 1
            }
            ranges[placement.copy] = (placement, start..<instances.count)
        }
        var bytes = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        append(UInt32(1))
        append(sourceRevision)
        append(seed)
        for item in instances {
            if cancelled() { throw CancellationError() }
            append(item.identifier.rawValue)
            append(item.entityIdentifier.rawValue)
            append(item.meshIdentifier.rawValue)
            append(item.visibilityMask)
            let pose = item.currentPose
            for i in 0..<3 { append(pose.position.meters[i] == 0 ? UInt64(0) : pose.position.meters[i].bitPattern) }
            for i in 0..<4 { append(pose.orientation.xyzw[i] == 0 ? UInt32(0) : pose.orientation.xyzw[i].bitPattern) }
            append(pose.scale.x.bitPattern)
        }
        sha256 = Array(SHA256.hash(data: bytes))
        if cancelled() { throw CancellationError() }
        self.prefab = prefab
        self.seed = seed
        self.sourceRevision = sourceRevision
        self.instances = instances
        self.ranges = ranges
        rebuiltCopies = rebuilt
    }
}
