import CryptoKit
import Foundation
import simd

/// Compose copies of different validated static prefabs by attachment to
/// instantiated nodes. The consumer owns template IDs, copy lifetimes and
/// local transforms. No entities, meshes or renderer resources are created.
public struct ScenePrefabHierarchyV1: Sendable {
    public enum Failure: Error, Equatable {
        case budget
        case invalidIdentity
        case unsupportedVersion(Int)
        case unknownTemplate(copy: UInt32)
        case unknownParent(copy: UInt32)
        case unknownAnchor(copy: UInt32)
        case cycle
        case depthExceeded(copy: UInt32)
        case invalidTransform(copy: UInt32)
        case invalidOverride(copy: UInt32, reason: ScenePrefabV1.Failure)
    }

    public struct Template: Equatable, Sendable {
        public let id: UInt64
        public let revision: UInt64
        public let prefab: ScenePrefabV1

        public init(id: UInt64, revision: UInt64, prefab: ScenePrefabV1) {
            self.id = id
            self.revision = revision
            self.prefab = prefab
        }
    }

    public struct Attachment: Equatable, Sendable {
        public let parentCopy: UInt32
        /// Local nonzero node ID in the parent copy's prefab.
        public let parentNode: UInt32

        public init(parentCopy: UInt32, parentNode: UInt32) {
            self.parentCopy = parentCopy
            self.parentNode = parentNode
        }
    }

    public struct Placement: Equatable, Sendable {
        public let copy: UInt32
        public let templateID: UInt64
        public let attachment: Attachment?
        /// Absolute world anchor if unattached, parent-node-local if attached.
        public let root: SceneRenderPose
        public let meshOverrides: [UInt64: UInt64]
        public let poseOverrides: [UInt64: SceneRenderPose]

        public init(copy: UInt32, templateID: UInt64, root: SceneRenderPose,
                    attachment: Attachment? = nil, meshOverrides: [UInt64: UInt64] = [:],
                    poseOverrides: [UInt64: SceneRenderPose] = [:]) throws {
            guard meshOverrides.count <= 64, poseOverrides.count <= 64 else { throw Failure.budget }
            self.copy = copy
            self.templateID = templateID
            self.attachment = attachment
            self.root = root
            self.meshOverrides = Dictionary(uniqueKeysWithValues: meshOverrides.map { ($0.key, $0.value) })
            self.poseOverrides = Dictionary(uniqueKeysWithValues: poseOverrides.map { ($0.key, $0.value) })
        }
    }

    public let sourceRevision: UInt64
    public let instances: [SceneRenderInstance]
    /// Output digest includes schema/source revision, not external mesh bytes.
    public let sha256: [UInt8]
    public let rebuiltCopies: Int
    public let removedCopies: [UInt32]
    public var logicalInstanceBytes: Int { instances.count * MemoryLayout<SceneRenderInstance>.stride }

    private struct Entry: Sendable {
        let template: Template
        let placement: Placement
        let resolvedRoot: SceneRenderPose
        let range: Range<Int>
    }
    private let entries: [UInt32: Entry]

    /// All references, budgets and topology are checked before publication.
    /// A failure or cancellation leaves the caller's prior result untouched.
    /// Bound the active hierarchy, never the game's global world extent.
    public init(schemaVersion: Int, sourceRevision: UInt64, templates: [Template], placements: [Placement],
                maximumInstances: Int, maximumDepth: Int,
                previous: Self? = nil, cancelled: () -> Bool = { false }) throws {
        guard schemaVersion == 1 else { throw Failure.unsupportedVersion(schemaVersion) }
        guard sourceRevision != 0 else { throw Failure.invalidIdentity }
        guard (0...64).contains(templates.count), placements.count <= 256,
              (0...SceneDocument.maximumInstanceCount).contains(maximumInstances),
              (1...64).contains(maximumDepth) else { throw Failure.budget }
        var templateByID: [UInt64: Template] = [:]
        for template in templates {
            guard template.id != 0, template.revision != 0,
                  templateByID.updateValue(template, forKey: template.id) == nil else { throw Failure.invalidIdentity }
        }
        var copyIDs = Set<UInt32>()
        var remaining = maximumInstances
        let sorted = placements.sorted { $0.copy < $1.copy }
        for placement in sorted {
            if cancelled() { throw CancellationError() }
            guard placement.copy != 0, copyIDs.insert(placement.copy).inserted else { throw Failure.invalidIdentity }
            guard let template = templateByID[placement.templateID] else {
                throw Failure.unknownTemplate(copy: placement.copy)
            }
            guard template.prefab.count <= remaining else { throw Failure.budget }
            remaining -= template.prefab.count
            guard Self.uniform(placement.root) else { throw Failure.invalidTransform(copy: placement.copy) }
        }
        for placement in sorted {
            if let attachment = placement.attachment {
                guard copyIDs.contains(attachment.parentCopy) else {
                    throw Failure.unknownParent(copy: placement.copy)
                }
                guard attachment.parentNode != 0 else { throw Failure.unknownAnchor(copy: placement.copy) }
            }
        }

        // Resolve parent-before-child order once. At most 256 passes over
        // 256 placements; no unbounded recursion or global scene walk.
        var depth: [UInt32: Int] = [:]
        var order: [Placement] = []
        order.reserveCapacity(sorted.count)
        while order.count < sorted.count {
            if cancelled() { throw CancellationError() }
            let before = order.count
            for placement in sorted where depth[placement.copy] == nil {
                let level: Int
                if let parent = placement.attachment {
                    guard let parentDepth = depth[parent.parentCopy] else { continue }
                    level = parentDepth + 1
                } else {
                    level = 1
                }
                guard level <= maximumDepth else { throw Failure.depthExceeded(copy: placement.copy) }
                depth[placement.copy] = level
                order.append(placement)
            }
            guard order.count > before else { throw Failure.cycle }
        }

        var resolved = [SceneRenderInstance]()
        resolved.reserveCapacity(maximumInstances - remaining)
        var anchors = [UInt64: SceneRenderPose](minimumCapacity: maximumInstances - remaining)
        var resultEntries = [UInt32: Entry]()
        var rebuilt = 0
        for placement in order {
            if cancelled() { throw CancellationError() }
            guard let template = templateByID[placement.templateID] else {
                throw Failure.unknownTemplate(copy: placement.copy)
            }
            let worldRoot: SceneRenderPose
            if let attachment = placement.attachment {
                let key = UInt64(attachment.parentCopy) << 32 | UInt64(attachment.parentNode)
                guard let parent = anchors[key] else { throw Failure.unknownAnchor(copy: placement.copy) }
                guard let composed = Self.compose(parent: parent, local: placement.root) else {
                    throw Failure.invalidTransform(copy: placement.copy)
                }
                worldRoot = composed
            } else {
                worldRoot = placement.root
            }

            let start = resolved.count
            if let previous, previous.sourceRevision == sourceRevision,
               let prior = previous.entries[placement.copy], prior.template == template,
               prior.placement == placement, prior.resolvedRoot == worldRoot {
                resolved.append(contentsOf: previous.instances[prior.range])
            } else {
                do {
                    resolved += try template.prefab.instantiate(copy: placement.copy, root: worldRoot,
                        meshOverrides: placement.meshOverrides, poseOverrides: placement.poseOverrides)
                } catch let error as ScenePrefabV1.Failure {
                    throw Failure.invalidOverride(copy: placement.copy, reason: error)
                }
                rebuilt += 1
            }
            let range = start..<resolved.count
            for index in range {
                if cancelled() { throw CancellationError() }
                let item = resolved[index]
                anchors[item.identifier.rawValue] = item.currentPose
            }
            resultEntries[placement.copy] = .init(template: template, placement: placement,
                                                   resolvedRoot: worldRoot, range: range)
        }

        // Hash the canonical traversal's resolved static output using a
        // fixed-width record, normalizing signed zero like SeededSceneV1.
        var hash = SHA256()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { hash.update(bufferPointer: $0) }
        }
        append(UInt32(1)); append(sourceRevision)
        for item in resolved {
            if cancelled() { throw CancellationError() }
            append(item.identifier.rawValue); append(item.entityIdentifier.rawValue)
            append(item.meshIdentifier.rawValue); append(item.visibilityMask)
            let pose = item.currentPose
            for i in 0..<3 { append(pose.position.meters[i] == 0 ? UInt64(0) : pose.position.meters[i].bitPattern) }
            for i in 0..<4 { append(pose.orientation.xyzw[i] == 0 ? UInt32(0) : pose.orientation.xyzw[i].bitPattern) }
            append(pose.scale.x.bitPattern)
        }
        if cancelled() { throw CancellationError() }

        self.sourceRevision = sourceRevision
        self.instances = resolved
        self.entries = resultEntries
        sha256 = Array(hash.finalize())
        rebuiltCopies = rebuilt
        removedCopies = previous?.entries.keys.filter { !copyIDs.contains($0) }.sorted() ?? []
    }

    /// Build through the existing renderer-neutral snapshot contract and
    /// refuse visible instances beyond any destination view's local budget.
    public func makeSnapshot(frameIdentifier: UInt64, views: [SceneRenderView],
                             budget: SceneRenderSnapshotBudget) -> RenderSceneSnapshot? {
        guard let snapshot = RenderSceneSnapshot(frameIdentifier: frameIdentifier, interpolationAlpha: 0,
            views: views, instances: instances, budget: budget),
              views.allSatisfy({ view in
                  instances.allSatisfy { item in !item.isVisible(in: view) || item.localPosition(in: view, at: 0) != nil }
              }) else { return nil }
        return snapshot
    }

    private static func uniform(_ pose: SceneRenderPose) -> Bool {
        pose.scale.x > 0 && pose.scale.x == pose.scale.y && pose.scale.y == pose.scale.z
    }

    private static func compose(parent: SceneRenderPose, local: SceneRenderPose) -> SceneRenderPose? {
        guard uniform(parent), uniform(local) else { return nil }
        let rotation = simd_normalize(simd_quatd(vector: SIMD4<Double>(parent.orientation.xyzw)))
        let offset = rotation.act(local.position.meters * Double(parent.scale.x))
        let combined = rotation * simd_quatd(vector: SIMD4<Double>(local.orientation.xyzw))
        guard let position = parent.position.offset(by: offset),
              let orientation = SceneRenderOrientation(xyzw: SIMD4<Float>(combined.vector)) else { return nil }
        return SceneRenderPose(position: position, orientation: orientation, scale: parent.scale * local.scale)
    }
}
