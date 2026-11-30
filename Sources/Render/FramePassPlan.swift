/// A bounded list of pass dependencies validated in the order the caller will encode.
/// A resource has at most one writer. Imports are read-only and available from the start.
package struct FramePassPlan<PassID: Hashable & Sendable, ResourceID: Hashable & Sendable> {
    package struct Pass {
        package let id: PassID
        package let reads: [ResourceID]
        package let writes: [ResourceID]

        package init(_ id: PassID, reads: [ResourceID] = [], writes: [ResourceID] = []) {
            self.id = id
            self.reads = reads
            self.writes = writes
        }
    }

    package enum ValidationError: Error, Equatable {
        case capacityExceeded
        case noPasses
        case duplicatePass(PassID)
        case duplicateAccess(pass: PassID, resource: ResourceID)
        case writeToImport(ResourceID)
        case multipleWriters(ResourceID)
        case readBeforeWrite(pass: PassID, resource: ResourceID)
    }

    package static var maximumPasses: Int { 16 }
    package static var maximumResources: Int { 32 }

    package let orderedPasses: [PassID]
    /// Inclusive indices of the first and last declared access. This is logical use inside a
    /// command buffer. Actual storage must stay alive until the GPU has finished using it.
    package let uses: [ResourceID: ClosedRange<Int>]

    package init(passes: [Pass], imports: Set<ResourceID> = []) throws {
        guard !passes.isEmpty else { throw ValidationError.noPasses }
        guard passes.count <= Self.maximumPasses, imports.count <= Self.maximumResources,
              passes.allSatisfy({ $0.reads.count <= Self.maximumResources &&
                $0.writes.count <= Self.maximumResources - $0.reads.count }) else {
            throw ValidationError.capacityExceeded
        }
        var passIDs = Set<PassID>()
        var written = imports
        var resources = imports
        var uses: [ResourceID: ClosedRange<Int>] = [:]

        for (index, pass) in passes.enumerated() {
            guard passIDs.insert(pass.id).inserted else { throw ValidationError.duplicatePass(pass.id) }
            var accesses = Set<ResourceID>()
            for resource in pass.reads + pass.writes {
                guard accesses.insert(resource).inserted else {
                    throw ValidationError.duplicateAccess(pass: pass.id, resource: resource)
                }
                resources.insert(resource)
                guard resources.count <= Self.maximumResources else { throw ValidationError.capacityExceeded }
                uses[resource] = (uses[resource]?.lowerBound ?? index)...index
            }
            for resource in pass.reads where !written.contains(resource) {
                throw ValidationError.readBeforeWrite(pass: pass.id, resource: resource)
            }
            for resource in pass.writes {
                guard !imports.contains(resource) else { throw ValidationError.writeToImport(resource) }
                guard written.insert(resource).inserted else { throw ValidationError.multipleWriters(resource) }
            }
        }
        orderedPasses = passes.map(\.id)
        self.uses = uses
    }
}
