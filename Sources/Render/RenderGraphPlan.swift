import Foundation

enum RenderGraphError: Error, Equatable, Sendable {
    case emptyGraph
    case tooManyPasses
    case tooManyResources
    case tooManyPassDependencies
    case tooManyResourceReferences
    case invalidIdentifier
    case invalidAllocationBudget
    case duplicatePass(String)
    case duplicateResource(String)
    case unknownPassDependency(String)
    case selfDependency(String)
    case unknownResource(String)
    case unusedResource(String)
    case resourceReadBeforeWrite(String)
    case multipleWriters(String)
    case invalidAllocation(String)
    case invalidTextureDescriptor(String)
    case invalidTextureHeapSize(String)
    case textureAllocationFailed(String)
    case allocationOverflow
    case allocationBudgetExceeded(limit: Int)
    case invalidShadowMapCount(Int)
    case dependencyCycle
}

struct RenderGraphResourceDescriptor: Equatable, Sendable {
    let identifier: String
    /// Nil means the resource is supplied by the caller and is not allocated by this graph.
    let allocationByteCount: Int?
    let textureDescriptor: RenderGraphTextureDescriptor?
    let initiallyAvailable: Bool
    /// True when texture metadata describes caller-owned storage rather than a graph allocation.
    let isExternalTexture: Bool

    init(identifier: String, allocationByteCount: Int?, textureDescriptor: RenderGraphTextureDescriptor? = nil,
         initiallyAvailable: Bool = false, isExternalTexture: Bool = false) {
        self.identifier = identifier
        self.allocationByteCount = allocationByteCount
        self.textureDescriptor = textureDescriptor
        self.initiallyAvailable = initiallyAvailable
        self.isExternalTexture = isExternalTexture
    }
}

struct RenderGraphPassDescriptor: Equatable, Sendable {
    let identifier: String
    let dependencies: Set<String>
    let reads: Set<String>
    let writes: Set<String>

    init(identifier: String, dependencies: Set<String> = [], reads: Set<String> = [], writes: Set<String> = []) {
        self.identifier = identifier
        self.dependencies = dependencies
        self.reads = reads
        self.writes = writes
    }
}

struct RenderGraphResourceLifetime: Equatable, Sendable {
    let firstPassIndex: Int
    let lastPassIndex: Int
}

/// A small, deterministic dependency plan. It validates order and a conservative sum of
/// graph-owned bytes; it does not allocate Metal resources or alias transient storage.
struct RenderGraphPlan: Equatable, Sendable {
    static let maximumPasses = 64
    static let maximumResources = 128
    static let maximumIdentifierBytes = 64

    let orderedPassIdentifiers: [String]
    let resourceLifetimes: [String: RenderGraphResourceLifetime]
    let declaredAllocationByteCount: Int
    let declaredNonTextureAllocationByteCount: Int
    let allocationBudgetBytes: Int
    let textureDescriptors: [String: RenderGraphTextureDescriptor]

    static func compile(resources: [RenderGraphResourceDescriptor],
                        passes: [RenderGraphPassDescriptor],
                        allocationBudgetBytes: Int) throws -> RenderGraphPlan {
        guard !passes.isEmpty else { throw RenderGraphError.emptyGraph }
        guard passes.count <= maximumPasses else { throw RenderGraphError.tooManyPasses }
        guard resources.count <= maximumResources else { throw RenderGraphError.tooManyResources }
        guard allocationBudgetBytes >= 0 else { throw RenderGraphError.invalidAllocationBudget }

        var resourceByID: [String: RenderGraphResourceDescriptor] = [:]
        var textureDescriptors: [String: RenderGraphTextureDescriptor] = [:]
        var declaredAllocationByteCount = 0
        var declaredNonTextureAllocationByteCount = 0
        for resource in resources {
            guard isValidIdentifier(resource.identifier) else { throw RenderGraphError.invalidIdentifier }
            guard resourceByID[resource.identifier] == nil else {
                throw RenderGraphError.duplicateResource(resource.identifier)
            }
            let byteCount: Int?
            if let textureDescriptor = resource.textureDescriptor {
                guard resource.allocationByteCount == nil, textureDescriptor.logicalByteCount != nil else {
                    throw RenderGraphError.invalidTextureDescriptor(resource.identifier)
                }
                if resource.isExternalTexture {
                    byteCount = nil
                } else {
                    guard !resource.initiallyAvailable else {
                        throw RenderGraphError.invalidTextureDescriptor(resource.identifier)
                    }
                    byteCount = textureDescriptor.logicalByteCount
                    textureDescriptors[resource.identifier] = textureDescriptor
                }
            } else {
                guard !resource.isExternalTexture else {
                    throw RenderGraphError.invalidTextureDescriptor(resource.identifier)
                }
                byteCount = resource.allocationByteCount
            }
            if let byteCount {
                guard byteCount > 0 else { throw RenderGraphError.invalidAllocation(resource.identifier) }
                let (total, overflow) = declaredAllocationByteCount.addingReportingOverflow(byteCount)
                guard !overflow else { throw RenderGraphError.allocationOverflow }
                guard total <= allocationBudgetBytes else {
                    throw RenderGraphError.allocationBudgetExceeded(limit: allocationBudgetBytes)
                }
                declaredAllocationByteCount = total
                if resource.textureDescriptor == nil {
                    let (nonTextureTotal, nonTextureOverflow) = declaredNonTextureAllocationByteCount.addingReportingOverflow(byteCount)
                    guard !nonTextureOverflow else { throw RenderGraphError.allocationOverflow }
                    declaredNonTextureAllocationByteCount = nonTextureTotal
                }
            }
            resourceByID[resource.identifier] = resource
        }

        var passIndexByID: [String: Int] = [:]
        for (index, pass) in passes.enumerated() {
            guard pass.dependencies.count <= passes.count else {
                throw RenderGraphError.tooManyPassDependencies
            }
            guard pass.reads.count <= resources.count, pass.writes.count <= resources.count else {
                throw RenderGraphError.tooManyResourceReferences
            }
            guard isValidIdentifier(pass.identifier) else { throw RenderGraphError.invalidIdentifier }
            guard passIndexByID[pass.identifier] == nil else {
                throw RenderGraphError.duplicatePass(pass.identifier)
            }
            passIndexByID[pass.identifier] = index
        }

        var writers: [String: Int] = [:]
        for (index, pass) in passes.enumerated() {
            for resourceID in pass.reads.union(pass.writes) {
                guard isValidIdentifier(resourceID) else { throw RenderGraphError.invalidIdentifier }
                guard resourceByID[resourceID] != nil else { throw RenderGraphError.unknownResource(resourceID) }
            }
            for resourceID in pass.writes {
                guard writers[resourceID] == nil else { throw RenderGraphError.multipleWriters(resourceID) }
                writers[resourceID] = index
            }
        }

        var edges = Array(repeating: Set<Int>(), count: passes.count)
        var indegree = Array(repeating: 0, count: passes.count)
        func addEdge(from source: Int, to destination: Int) {
            guard source != destination, edges[source].insert(destination).inserted else { return }
            indegree[destination] += 1
        }

        for (index, pass) in passes.enumerated() {
            for dependency in pass.dependencies {
                guard isValidIdentifier(dependency) else { throw RenderGraphError.invalidIdentifier }
                guard let dependencyIndex = passIndexByID[dependency] else {
                    throw RenderGraphError.unknownPassDependency(dependency)
                }
                guard dependencyIndex != index else { throw RenderGraphError.selfDependency(pass.identifier) }
                addEdge(from: dependencyIndex, to: index)
            }
            for resourceID in pass.reads {
                let resource = resourceByID[resourceID]!
                if let writerIndex = writers[resourceID] {
                    if writerIndex == index {
                        guard resource.initiallyAvailable else {
                            throw RenderGraphError.resourceReadBeforeWrite(resourceID)
                        }
                    } else {
                        addEdge(from: writerIndex, to: index)
                    }
                } else if !resource.initiallyAvailable {
                    throw RenderGraphError.resourceReadBeforeWrite(resourceID)
                }
            }
        }

        var ready = (0..<passes.count).filter { indegree[$0] == 0 }
        var orderedIndices: [Int] = []
        orderedIndices.reserveCapacity(passes.count)
        while !ready.isEmpty {
            ready.sort()
            let next = ready.removeFirst()
            orderedIndices.append(next)
            for destination in edges[next].sorted() {
                indegree[destination] -= 1
                if indegree[destination] == 0 { ready.append(destination) }
            }
        }
        guard orderedIndices.count == passes.count else { throw RenderGraphError.dependencyCycle }

        var lifetimes: [String: RenderGraphResourceLifetime] = [:]
        for (orderedIndex, passIndex) in orderedIndices.enumerated() {
            let pass = passes[passIndex]
            for resourceID in pass.reads.union(pass.writes) {
                if let lifetime = lifetimes[resourceID] {
                    lifetimes[resourceID] = RenderGraphResourceLifetime(firstPassIndex: lifetime.firstPassIndex,
                                                                        lastPassIndex: orderedIndex)
                } else {
                    lifetimes[resourceID] = RenderGraphResourceLifetime(firstPassIndex: orderedIndex,
                                                                        lastPassIndex: orderedIndex)
                }
            }
        }
        for resource in resources where lifetimes[resource.identifier] == nil {
            throw RenderGraphError.unusedResource(resource.identifier)
        }

        return RenderGraphPlan(orderedPassIdentifiers: orderedIndices.map { passes[$0].identifier },
                               resourceLifetimes: lifetimes,
                               declaredAllocationByteCount: declaredAllocationByteCount,
                               declaredNonTextureAllocationByteCount: declaredNonTextureAllocationByteCount,
                               allocationBudgetBytes: allocationBudgetBytes,
                               textureDescriptors: textureDescriptors)
    }

    func makeExecution() -> RenderGraphExecution {
        RenderGraphExecution(orderedPassIdentifiers: orderedPassIdentifiers)
    }

    private static func isValidIdentifier(_ identifier: String) -> Bool {
        !identifier.isEmpty && identifier.utf8.prefix(maximumIdentifierBytes + 1).count <= maximumIdentifierBytes
    }
}

struct RenderGraphExecution {
    private let orderedPassIdentifiers: [String]
    private(set) var enteredPassCount = 0

    fileprivate init(orderedPassIdentifiers: [String]) {
        self.orderedPassIdentifiers = orderedPassIdentifiers
    }

    mutating func enter(_ passIdentifier: String) -> Bool {
        guard canEnter(passIdentifier) else { return false }
        enteredPassCount += 1
        return true
    }

    func canEnter(_ passIdentifier: String) -> Bool {
        orderedPassIdentifiers.indices.contains(enteredPassCount) &&
            orderedPassIdentifiers[enteredPassCount] == passIdentifier
    }

    var isComplete: Bool { enteredPassCount == orderedPassIdentifiers.count }
}

enum StreetRenderPassID: String {
    case shadow = "street.shadow"
    case scene = "street.scene"
    case motion = "street.motion"
}

enum StreetRenderGraph {
    static let maximumShadowMapCount = 2

    // Reserve one logical texture again for device-specific heap alignment and allocation rounding.
    static let allocationBudgetBytes = StreetDirectionalShadow.logicalTextureBytes * 2

    static func makePlans(shadowEnabled: Bool) throws -> [Bool: RenderGraphPlan] {
        try makePlans(shadowMapCount: shadowEnabled ? 1 : 0)
    }

    static func makePlans(shadowMapCount: Int) throws -> [Bool: RenderGraphPlan] {
        guard (0...maximumShadowMapCount).contains(shadowMapCount) else {
            throw RenderGraphError.invalidShadowMapCount(shadowMapCount)
        }
        let graphAllocationBudget = StreetDirectionalShadow.logicalTextureBytes * shadowMapCount * 2
        return [
            false: try makePlan(shadowMapCount: shadowMapCount, motionDiagnosticEnabled: false,
                                allocationBudgetBytes: graphAllocationBudget),
            true: try makePlan(shadowMapCount: shadowMapCount, motionDiagnosticEnabled: true,
                               allocationBudgetBytes: graphAllocationBudget)
        ]
    }

    private static func makePlan(shadowMapCount: Int, motionDiagnosticEnabled: Bool,
                                allocationBudgetBytes: Int) throws -> RenderGraphPlan {
        var resources = [
            RenderGraphResourceDescriptor(identifier: "camera.color", allocationByteCount: nil, initiallyAvailable: true),
            RenderGraphResourceDescriptor(identifier: "camera.depth", allocationByteCount: nil, initiallyAvailable: true)
        ]
        var passes: [RenderGraphPassDescriptor] = []
        var sceneReads: Set<String> = []

        if shadowMapCount > 0 {
            resources.append(RenderGraphResourceDescriptor(identifier: "shadow.depth",
                                                            allocationByteCount: nil,
                                                            textureDescriptor: RenderGraphTextureDescriptor(
                                                                width: StreetDirectionalShadow.resolution * shadowMapCount,
                                                                height: StreetDirectionalShadow.resolution,
                                                                format: .depth32Float,
                                                                usage: [.renderTarget, .shaderRead])))
            passes.append(RenderGraphPassDescriptor(identifier: StreetRenderPassID.shadow.rawValue,
                                                    writes: ["shadow.depth"]))
            sceneReads.insert("shadow.depth")
        }

        passes.append(RenderGraphPassDescriptor(identifier: StreetRenderPassID.scene.rawValue,
                                                reads: sceneReads,
                                                writes: ["camera.color", "camera.depth"]))

        if motionDiagnosticEnabled {
            resources.append(contentsOf: [
                RenderGraphResourceDescriptor(identifier: "motion.vectors", allocationByteCount: nil,
                                                initiallyAvailable: true),
                RenderGraphResourceDescriptor(identifier: "motion.identity", allocationByteCount: nil,
                                                initiallyAvailable: true),
                RenderGraphResourceDescriptor(identifier: "motion.depth", allocationByteCount: nil,
                                                initiallyAvailable: true)
            ])
            passes.append(RenderGraphPassDescriptor(identifier: StreetRenderPassID.motion.rawValue,
                                                    dependencies: [StreetRenderPassID.scene.rawValue],
                                                    writes: ["motion.vectors", "motion.identity", "motion.depth"]))
        }

        return try RenderGraphPlan.compile(resources: resources, passes: passes,
                                           allocationBudgetBytes: allocationBudgetBytes)
    }
}
