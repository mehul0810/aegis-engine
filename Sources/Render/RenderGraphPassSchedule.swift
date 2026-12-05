import Foundation

enum RenderGraphScheduleError: Error, Equatable, Sendable {
    case unknownResource(pass: String, resource: String)
    case duplicateResourceUse(pass: String, resource: String)
    case incompatibleResourceUse(pass: String, resource: String)
    case emptyOutputs
    case unknownOutput(String)
    case outputNotWritten(String)
    case outputNotStored(String)
    case undefinedStoredAttachment(pass: String, resource: String)
    case readAfterDiscard(String)
    case tooManyColorAttachments(pass: String)
    case tooManyDepthAttachments(pass: String)
    case attachmentExtentMismatch(pass: String)
    case transferExtentMismatch(pass: String)
    case transferFormatMismatch(pass: String)
    case invalidTransferPass(pass: String)
}

enum RenderGraphAttachmentLoadIntent: Equatable, Sendable {
    case clear
    case load
    /// The attachment starts undefined and may only be discarded by this schedule.
    case dontCare
}

enum RenderGraphAttachmentStoreIntent: Equatable, Sendable {
    case store
    case dontCare
}

/// Pass-side texture use. Attachment intents describe render-pass behavior, not Metal storage mode.
enum RenderGraphPassStorageIntent: Equatable, Sendable {
    case sampledTexture
    case colorAttachment(load: RenderGraphAttachmentLoadIntent, store: RenderGraphAttachmentStoreIntent)
    case depthAttachment(load: RenderGraphAttachmentLoadIntent, store: RenderGraphAttachmentStoreIntent)
    case transferSource
    case transferDestination
}

struct RenderGraphPassResourceUse: Equatable, Sendable {
    let resourceIdentifier: String
    let storageIntent: RenderGraphPassStorageIntent

    init(_ resourceIdentifier: String, storageIntent: RenderGraphPassStorageIntent) {
        self.resourceIdentifier = resourceIdentifier
        self.storageIntent = storageIntent
    }
}

struct RenderGraphExecutablePassDescriptor: Equatable, Sendable {
    let identifier: String
    let dependencies: Set<String>
    let resourceUses: [RenderGraphPassResourceUse]

    init(identifier: String, dependencies: Set<String> = [],
         resourceUses: [RenderGraphPassResourceUse]) {
        self.identifier = identifier
        self.dependencies = dependencies
        self.resourceUses = resourceUses
    }
}

enum RenderGraphQueuePolicy: Equatable, Sendable {
    /// All scheduled passes for a frame execute in order on one command queue.
    case single
}

/// Validated, data-only pass contract layered over the bounded resource/dependency compiler.
/// It describes scheduling and attachment intent; it does not encode Metal commands.
struct RenderGraphPassSchedule: Equatable, Sendable {
    let graphPlan: RenderGraphPlan
    let orderedPasses: [RenderGraphExecutablePassDescriptor]
    let inputs: Set<String>
    let outputs: Set<String>
    let queuePolicy: RenderGraphQueuePolicy = .single

    static func compile(resources: [RenderGraphResourceDescriptor],
                        passes: [RenderGraphExecutablePassDescriptor],
                        outputs: Set<String>,
                        allocationBudgetBytes: Int) throws -> RenderGraphPassSchedule {
        guard resources.count <= RenderGraphPlan.maximumResources else {
            throw RenderGraphError.tooManyResources
        }
        guard passes.count <= RenderGraphPlan.maximumPasses else {
            throw RenderGraphError.tooManyPasses
        }
        guard !outputs.isEmpty else { throw RenderGraphScheduleError.emptyOutputs }
        guard outputs.count <= resources.count else { throw RenderGraphError.tooManyResourceReferences }

        var resourcesByIdentifier: [String: RenderGraphResourceDescriptor] = [:]
        for resource in resources {
            guard isValidIdentifier(resource.identifier) else { throw RenderGraphError.invalidIdentifier }
            guard resourcesByIdentifier.updateValue(resource, forKey: resource.identifier) == nil else {
                throw RenderGraphError.duplicateResource(resource.identifier)
            }
        }
        for output in outputs where !isValidIdentifier(output) {
            throw RenderGraphError.invalidIdentifier
        }

        var graphPasses: [RenderGraphPassDescriptor] = []
        graphPasses.reserveCapacity(passes.count)
        var inputs: Set<String> = []
        var writtenResources: Set<String> = []
        var storedResources: Set<String> = []

        for pass in passes {
            guard pass.dependencies.count <= passes.count else {
                throw RenderGraphError.tooManyPassDependencies
            }
            guard isValidIdentifier(pass.identifier),
                  pass.dependencies.allSatisfy(isValidIdentifier) else {
                throw RenderGraphError.invalidIdentifier
            }
            guard pass.resourceUses.count <= RenderGraphPlan.maximumResources else {
                throw RenderGraphError.tooManyResourceReferences
            }
            var reads: Set<String> = []
            var writes: Set<String> = []
            var seenResources: Set<String> = []
            var colorAttachmentCount = 0
            var depthAttachmentCount = 0
            var attachmentWidth: Int?
            var attachmentHeight: Int?
            var transferWidth: Int?
            var transferHeight: Int?
            var transferFormat: RenderGraphTextureFormat?
            var transferSourceCount = 0
            var transferDestinationCount = 0
            var hasRenderUse = false

            for use in pass.resourceUses {
                let identifier = use.resourceIdentifier
                guard isValidIdentifier(identifier) else { throw RenderGraphError.invalidIdentifier }
                guard seenResources.insert(identifier).inserted else {
                    throw RenderGraphScheduleError.duplicateResourceUse(pass: pass.identifier,
                                                                        resource: identifier)
                }
                guard let resource = resourcesByIdentifier[identifier] else {
                    throw RenderGraphScheduleError.unknownResource(pass: pass.identifier,
                                                                   resource: identifier)
                }
                guard let texture = resource.textureDescriptor else {
                    throw RenderGraphScheduleError.incompatibleResourceUse(pass: pass.identifier,
                                                                           resource: identifier)
                }

                switch use.storageIntent {
                case .sampledTexture:
                    hasRenderUse = true
                    guard texture.usage.contains(.shaderRead) else {
                        throw RenderGraphScheduleError.incompatibleResourceUse(pass: pass.identifier,
                                                                               resource: identifier)
                    }
                    reads.insert(identifier)
                    inputs.insert(identifier)
                case let .colorAttachment(load, store):
                    hasRenderUse = true
                    colorAttachmentCount += 1
                    guard colorAttachmentCount == 1 else {
                        throw RenderGraphScheduleError.tooManyColorAttachments(pass: pass.identifier)
                    }
                    guard texture.usage.contains(.renderTarget), texture.format != .depth32Float else {
                        throw RenderGraphScheduleError.incompatibleResourceUse(pass: pass.identifier,
                                                                               resource: identifier)
                    }
                    if attachmentWidth != nil,
                       (attachmentWidth != texture.width || attachmentHeight != texture.height) {
                        throw RenderGraphScheduleError.attachmentExtentMismatch(pass: pass.identifier)
                    }
                    attachmentWidth = texture.width
                    attachmentHeight = texture.height
                    try validateAttachmentContents(load, store, pass: pass.identifier, resource: identifier)
                    if load == .load {
                        reads.insert(identifier)
                        inputs.insert(identifier)
                    }
                    writes.insert(identifier)
                    writtenResources.insert(identifier)
                    if store == .store { storedResources.insert(identifier) }
                case let .depthAttachment(load, store):
                    hasRenderUse = true
                    depthAttachmentCount += 1
                    guard depthAttachmentCount == 1 else {
                        throw RenderGraphScheduleError.tooManyDepthAttachments(pass: pass.identifier)
                    }
                    guard texture.usage.contains(.renderTarget), texture.format == .depth32Float else {
                        throw RenderGraphScheduleError.incompatibleResourceUse(pass: pass.identifier,
                                                                               resource: identifier)
                    }
                    if attachmentWidth != nil,
                       (attachmentWidth != texture.width || attachmentHeight != texture.height) {
                        throw RenderGraphScheduleError.attachmentExtentMismatch(pass: pass.identifier)
                    }
                    attachmentWidth = texture.width
                    attachmentHeight = texture.height
                    try validateAttachmentContents(load, store, pass: pass.identifier, resource: identifier)
                    if load == .load {
                        reads.insert(identifier)
                        inputs.insert(identifier)
                    }
                    writes.insert(identifier)
                    writtenResources.insert(identifier)
                    if store == .store { storedResources.insert(identifier) }
                case .transferSource, .transferDestination:
                    if use.storageIntent == .transferSource {
                        transferSourceCount += 1
                    } else {
                        transferDestinationCount += 1
                    }
                    guard texture.format != .depth32Float else {
                        throw RenderGraphScheduleError.incompatibleResourceUse(pass: pass.identifier,
                                                                               resource: identifier)
                    }
                    if let transferWidth,
                       (transferWidth != texture.width || transferHeight != texture.height) {
                        throw RenderGraphScheduleError.transferExtentMismatch(pass: pass.identifier)
                    }
                    if let transferFormat, transferFormat != texture.format {
                        throw RenderGraphScheduleError.transferFormatMismatch(pass: pass.identifier)
                    }
                    transferWidth = texture.width
                    transferHeight = texture.height
                    transferFormat = texture.format
                    switch use.storageIntent {
                    case .transferSource:
                        reads.insert(identifier)
                        inputs.insert(identifier)
                    case .transferDestination:
                        writes.insert(identifier)
                        writtenResources.insert(identifier)
                        storedResources.insert(identifier)
                    default:
                        break
                    }
                }
            }

            if transferSourceCount > 0 || transferDestinationCount > 0 {
                guard !hasRenderUse, transferSourceCount == 1, transferDestinationCount == 1 else {
                    throw RenderGraphScheduleError.invalidTransferPass(pass: pass.identifier)
                }
            }

            graphPasses.append(RenderGraphPassDescriptor(identifier: pass.identifier,
                                                         dependencies: pass.dependencies,
                                                         reads: reads, writes: writes))
        }

        let graphPlan = try RenderGraphPlan.compile(resources: resources, passes: graphPasses,
                                                    allocationBudgetBytes: allocationBudgetBytes)
        for output in outputs {
            guard resourcesByIdentifier[output] != nil else {
                throw RenderGraphScheduleError.unknownOutput(output)
            }
            guard writtenResources.contains(output) else {
                throw RenderGraphScheduleError.outputNotWritten(output)
            }
            guard storedResources.contains(output) else { throw RenderGraphScheduleError.outputNotStored(output) }
        }

        var passIndexByIdentifier: [String: Int] = [:]
        for (index, pass) in graphPlan.orderedPassIdentifiers.enumerated() {
            passIndexByIdentifier[pass] = index
        }
        for pass in passes {
            for use in pass.resourceUses {
                let storeIntent: RenderGraphAttachmentStoreIntent?
                switch use.storageIntent {
                case .sampledTexture:
                    storeIntent = nil
                case let .colorAttachment(_, store), let .depthAttachment(_, store):
                    storeIntent = store
                case .transferSource, .transferDestination:
                    storeIntent = nil
                }
                guard storeIntent == .dontCare else { continue }
                let resource = use.resourceIdentifier
                let lastUseIndex = graphPlan.resourceLifetimes[resource]?.lastPassIndex ?? 0
                let attachmentPassIndex = passIndexByIdentifier[pass.identifier] ?? 0
                if lastUseIndex > attachmentPassIndex {
                    throw RenderGraphScheduleError.readAfterDiscard(resource)
                }
            }
        }

        let passByIdentifier = Dictionary(uniqueKeysWithValues: passes.map { ($0.identifier, $0) })
        let orderedPasses = graphPlan.orderedPassIdentifiers.compactMap { passByIdentifier[$0] }
        return RenderGraphPassSchedule(graphPlan: graphPlan, orderedPasses: orderedPasses,
                                       inputs: inputs, outputs: outputs)
    }

    private static func validateAttachmentContents(_ load: RenderGraphAttachmentLoadIntent,
                                                   _ store: RenderGraphAttachmentStoreIntent,
                                                   pass: String, resource: String) throws {
        // A store preserves the result, but does not initialize pixels a draw did not touch.
        guard load != .dontCare || store != .store else {
            throw RenderGraphScheduleError.undefinedStoredAttachment(pass: pass, resource: resource)
        }
    }

    func makeExecution() -> RenderGraphPassScheduleExecution {
        RenderGraphPassScheduleExecution(graphExecution: graphPlan.makeExecution())
    }
}

struct RenderGraphPassScheduleExecution {
    private var graphExecution: RenderGraphExecution

    fileprivate init(graphExecution: RenderGraphExecution) {
        self.graphExecution = graphExecution
    }

    func canEnter(_ passIdentifier: String) -> Bool {
        graphExecution.canEnter(passIdentifier)
    }

    mutating func enter(_ passIdentifier: String) -> Bool {
        graphExecution.enter(passIdentifier)
    }

    var isComplete: Bool { graphExecution.isComplete }
}

private func isValidIdentifier(_ identifier: String) -> Bool {
    !identifier.isEmpty &&
        identifier.utf8.prefix(RenderGraphPlan.maximumIdentifierBytes + 1).count <= RenderGraphPlan.maximumIdentifierBytes
}
