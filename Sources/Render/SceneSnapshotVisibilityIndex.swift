import simd

/// One sphere from the active view-relative instance set. `sourceIndex` maps an
/// index result back to the caller's stable snapshot order.
struct SceneSnapshotVisibilityItem: Sendable {
    let sourceIndex: Int
    let center: SIMD3<Float>
    let radiusMeters: Double
}

struct SceneSnapshotVisibilityQuery: Equatable, Sendable {
    /// Source indices are sorted to preserve the scan's deterministic order.
    let sourceIndices: [Int]
    let nodeTests: Int
    let sphereTests: Int
}

/// A bounded static BVH for one active set. It is a CPU broad phase only: leaf
/// spheres still use `SceneSnapshotCameraFrustum`, the current scan reference.
/// Callers query it independently for camera and shadow views; no occlusion
/// result is inferred from this hierarchy.
struct SceneSnapshotVisibilityIndex: Sendable {
    static let maximumItemCount = 65_536
    static let leafCapacity = 8

    private struct Bounds: Sendable {
        let minimum: SIMD3<Double>
        let maximum: SIMD3<Double>

        var center: SIMD3<Double> { minimum * 0.5 + maximum * 0.5 }
        var halfExtent: SIMD3<Double> { maximum * 0.5 - minimum * 0.5 }

        static func enclosing(_ lhs: Self, _ rhs: Self) -> Self {
            Self(minimum: simd_min(lhs.minimum, rhs.minimum),
                 maximum: simd_max(lhs.maximum, rhs.maximum))
        }

        static func sphere(center: SIMD3<Float>, radius: Double) -> Self? {
            guard center.x.isFinite, center.y.isFinite, center.z.isFinite,
                  radius.isFinite, radius >= 0 else { return nil }
            let center = SIMD3<Double>(Double(center.x), Double(center.y), Double(center.z))
            let radius = SIMD3<Double>(repeating: radius)
            let minimum = center - radius
            let maximum = center + radius
            guard minimum.x.isFinite, minimum.y.isFinite, minimum.z.isFinite,
                  maximum.x.isFinite, maximum.y.isFinite, maximum.z.isFinite else { return nil }
            return Self(minimum: minimum, maximum: maximum)
        }
    }

    private struct IndexedItem: Sendable {
        let sourceIndex: Int
        let center: SIMD3<Float>
        let radiusMeters: Double
        let bounds: Bounds
    }

    private struct Node: Sendable {
        let bounds: Bounds
        let itemRange: Range<Int>
        let leftChild: Int
        let rightChild: Int

        var isLeaf: Bool { leftChild < 0 }
    }

    private struct Builder {
        let items: [IndexedItem]
        var orderedItemIndices: [Int]
        var nodes: [Node] = []

        init(items: [IndexedItem]) {
            self.items = items
            orderedItemIndices = Array(items.indices)
            if !items.isEmpty {
                nodes.reserveCapacity((items.count / SceneSnapshotVisibilityIndex.leafCapacity) * 2 + 1)
            }
        }

        mutating func build(start: Int, end: Int) -> Int {
            var nodeBounds = items[orderedItemIndices[start]].bounds
            for position in (start + 1)..<end {
                nodeBounds = .enclosing(nodeBounds, items[orderedItemIndices[position]].bounds)
            }
            let nodeIndex = nodes.count
            nodes.append(Node(bounds: nodeBounds, itemRange: start..<end, leftChild: -1, rightChild: -1))
            guard end - start > SceneSnapshotVisibilityIndex.leafCapacity else { return nodeIndex }

            let extent = nodeBounds.halfExtent
            let axis: Int
            if extent.x >= extent.y, extent.x >= extent.z {
                axis = 0
            } else if extent.y >= extent.z {
                axis = 1
            } else {
                axis = 2
            }
            orderedItemIndices[start..<end].sort { lhs, rhs in
                let leftCenter = items[lhs].bounds.center[axis]
                let rightCenter = items[rhs].bounds.center[axis]
                if leftCenter != rightCenter { return leftCenter < rightCenter }
                return items[lhs].sourceIndex < items[rhs].sourceIndex
            }
            let middle = start + (end - start) / 2
            let left = build(start: start, end: middle)
            let right = build(start: middle, end: end)
            nodes[nodeIndex] = Node(bounds: nodeBounds, itemRange: start..<end,
                                    leftChild: left, rightChild: right)
            return nodeIndex
        }
    }

    private let items: [IndexedItem]
    private let alwaysVisibleSourceIndices: [Int]
    private let orderedItemIndices: [Int]
    private let nodes: [Node]
    private let rootNode: Int?

    /// Estimated retained array storage. Swift allocator metadata and spare
    /// capacity are excluded; this is a comparison aid, not physical RSS.
    var estimatedStorageBytes: Int {
        items.count * MemoryLayout<IndexedItem>.stride
            + alwaysVisibleSourceIndices.count * MemoryLayout<Int>.stride
            + orderedItemIndices.count * MemoryLayout<Int>.stride
            + nodes.count * MemoryLayout<Node>.stride
    }

    var indexedItemCount: Int { items.count }
    var alwaysVisibleItemCount: Int { alwaysVisibleSourceIndices.count }
    var nodeCount: Int { nodes.count }

    /// Returns `nil` for duplicate/negative source indices or an over-budget
    /// active set. Callers can retain the scan path when an index is unavailable.
    init?(items input: [SceneSnapshotVisibilityItem]) {
        guard input.count <= Self.maximumItemCount else { return nil }
        var sourceIndices = Set<Int>()
        sourceIndices.reserveCapacity(input.count)
        var items: [IndexedItem] = []
        var alwaysVisible: [Int] = []
        items.reserveCapacity(input.count)
        alwaysVisible.reserveCapacity(min(input.count, 8))

        for item in input {
            guard item.sourceIndex >= 0, sourceIndices.insert(item.sourceIndex).inserted else { return nil }
            guard let bounds = Bounds.sphere(center: item.center, radius: item.radiusMeters) else {
                // Match the scan's fail-open behavior for invalid or unbounded data.
                alwaysVisible.append(item.sourceIndex)
                continue
            }
            items.append(IndexedItem(sourceIndex: item.sourceIndex, center: item.center,
                                     radiusMeters: item.radiusMeters, bounds: bounds))
        }

        var builder = Builder(items: items)
        let root = items.isEmpty ? nil : builder.build(start: 0, end: items.count)
        self.items = items
        alwaysVisibleSourceIndices = alwaysVisible
        orderedItemIndices = builder.orderedItemIndices
        nodes = builder.nodes
        rootNode = root
    }

    private init(items: [IndexedItem], orderedItemIndices: [Int], nodes: [Node], rootNode: Int?) {
        self.items = items
        self.orderedItemIndices = orderedItemIndices
        self.nodes = nodes
        self.rootNode = rootNode
        alwaysVisibleSourceIndices = []
    }

    /// Refit an unchanged indexed roster in linear time, retaining leaf order.
    /// Invalid bounds or changed roster require rebuild or conservative scan.
    /// No implicit occlusion, no in-place mutation of an in-flight query.
    func refitted(items input: [SceneSnapshotVisibilityItem]) -> Self? {
        guard alwaysVisibleSourceIndices.isEmpty, input.count == items.count else { return nil }
        var updated = [IndexedItem]()
        updated.reserveCapacity(input.count)
        for (old, item) in zip(items, input) {
            guard item.sourceIndex == old.sourceIndex,
                  let bounds = Bounds.sphere(center: item.center, radius: item.radiusMeters) else { return nil }
            updated.append(.init(sourceIndex: item.sourceIndex, center: item.center,
                                 radiusMeters: item.radiusMeters, bounds: bounds))
        }
        var refreshed = nodes
        // Children were appended after their parent; reverse order makes
        // both refreshed child bounds available without re-sorting leaves.
        for index in refreshed.indices.reversed() {
            let node = nodes[index]
            let bounds: Bounds
            if node.isLeaf {
                var leaf = updated[orderedItemIndices[node.itemRange.lowerBound]].bounds
                for position in node.itemRange.dropFirst() {
                    leaf = .enclosing(leaf, updated[orderedItemIndices[position]].bounds)
                }
                bounds = leaf
            } else {
                bounds = .enclosing(refreshed[node.leftChild].bounds, refreshed[node.rightChild].bounds)
            }
            refreshed[index] = Node(bounds: bounds, itemRange: node.itemRange,
                                    leftChild: node.leftChild, rightChild: node.rightChild)
        }
        return Self(items: updated, orderedItemIndices: orderedItemIndices, nodes: refreshed, rootNode: rootNode)
    }

    func query(_ frustum: SceneSnapshotCameraFrustum) -> SceneSnapshotVisibilityQuery {
        var visible = alwaysVisibleSourceIndices
        var nodeTests = 0
        var sphereTests = 0
        if let rootNode {
            var pending = [rootNode]
            while let nodeIndex = pending.popLast() {
                let node = nodes[nodeIndex]
                nodeTests += 1
                guard frustum.intersectsAABB(center: node.bounds.center,
                                             halfExtent: node.bounds.halfExtent) else { continue }
                if node.isLeaf {
                    for position in node.itemRange {
                        let item = items[orderedItemIndices[position]]
                        sphereTests += 1
                        if frustum.intersectsSphere(center: item.center, radiusMeters: item.radiusMeters) {
                            visible.append(item.sourceIndex)
                        }
                    }
                } else {
                    // Push right first so the left partition is processed first.
                    pending.append(node.rightChild)
                    pending.append(node.leftChild)
                }
            }
        }
        visible.sort()
        return SceneSnapshotVisibilityQuery(sourceIndices: visible, nodeTests: nodeTests,
                                            sphereTests: sphereTests)
    }
}

/// Versioned CPU policy for caller-supplied projected geometric-error estimates.
/// The renderer uses the same entry threshold without allocating per-instance error arrays.
struct SceneSnapshotLODSelectionPolicy: Sendable {
    static let currentVersion: UInt16 = 1

    let version: UInt16
    let maximumProjectedErrorPixels: Double
    let hysteresisFraction: Double

    init?(version: UInt16 = currentVersion, maximumProjectedErrorPixels: Double,
          hysteresisFraction: Double = 0.1) {
        guard version == Self.currentVersion,
              maximumProjectedErrorPixels.isFinite,
              (0...64).contains(maximumProjectedErrorPixels),
              hysteresisFraction.isFinite, (0..<0.5).contains(hysteresisFraction) else { return nil }
        self.version = version
        self.maximumProjectedErrorPixels = maximumProjectedErrorPixels
        self.hysteresisFraction = hysteresisFraction
    }

    func threshold(for level: Int, previousLevel: Int?) -> Double {
        guard let previousLevel, level > previousLevel else { return maximumProjectedErrorPixels }
        return maximumProjectedErrorPixels * (1 - hysteresisFraction)
    }

    /// `projectedErrorsPixels` starts at full detail (zero error) and must be
    /// strictly increasing by level. Invalid inputs return `nil`, letting a
    /// caller retain full detail.
    func select(projectedErrorsPixels: [Double], previous: SceneSnapshotLODSelectionState? = nil)
        -> SceneSnapshotLODSelectionState? {
        guard let first = projectedErrorsPixels.first, first == 0 else { return nil }
        var prior = first
        for error in projectedErrorsPixels.dropFirst() {
            guard error.isFinite, error > prior else { return nil }
            prior = error
        }

        let baseline = Self.coarsestLevel(atMost: maximumProjectedErrorPixels,
                                          errors: projectedErrorsPixels)
        guard let previous, previous.version == version,
              projectedErrorsPixels.indices.contains(previous.levelIndex) else {
            return SceneSnapshotLODSelectionState(version: version, levelIndex: baseline)
        }
        if previous.levelIndex == baseline { return previous }

        if previous.levelIndex > baseline {
            // The configured error remains a hard quality ceiling. Hysteresis
            // only delays entering a coarser level; it never retains one after
            // its measured error rises above that ceiling.
            if projectedErrorsPixels[previous.levelIndex] <= maximumProjectedErrorPixels { return previous }
            return SceneSnapshotLODSelectionState(version: version, levelIndex: baseline)
        }

        let enterThreshold = threshold(for: baseline, previousLevel: previous.levelIndex)
        let coarserCandidate = Self.coarsestLevel(atMost: enterThreshold, errors: projectedErrorsPixels)
        let selected = coarserCandidate > previous.levelIndex ? coarserCandidate : previous.levelIndex
        return SceneSnapshotLODSelectionState(version: version, levelIndex: selected)
    }

    private static func coarsestLevel(atMost threshold: Double, errors: [Double]) -> Int {
        var selected = 0
        for index in errors.indices.dropFirst() {
            if errors[index] <= threshold { selected = index } else { break }
        }
        return selected
    }
}

struct SceneSnapshotLODSelectionState: Equatable, Sendable {
    let version: UInt16
    let levelIndex: Int
}
