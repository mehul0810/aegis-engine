import AegisCore
import Foundation
import Metal

/// V1 independently addressable RGBA8 levels with the existing snapshot
/// mip geometry and color policy. The consumer owns content identity,
/// storage integrity, and bounded loading of each level.
public struct TextureDetailManifest: Sendable {
    public enum Encoding: Equatable, Sendable { case linear, sRGB }
    public struct Level: Equatable, Sendable {
        public let index, width, height, byteCount: Int
    }

    public let contentRevision: UInt64
    public let encoding: Encoding
    public let levels: [Level]

    public init?(contentRevision: UInt64, width: Int, height: Int, encoding: Encoding) {
        guard contentRevision != 0,
              let dimensions = SceneSnapshotMaterialTexturePolicyV1.mipDimensions(width: width, height: height)
        else { return nil }
        self.contentRevision = contentRevision
        self.encoding = encoding
        self.levels = dimensions.enumerated().map { index, size in
            Level(index: index, width: size.width, height: size.height, byteCount: size.width * size.height * 4)
        }
    }

    public func logicalBytes(firstLevel: Int) -> Int? {
        guard levels.indices.contains(firstLevel) else { return nil }
        return levels[firstLevel...].reduce(0) { $0 + $1.byteCount }
    }

    /// Offline cook only. Store each noninterleaved level separately so a
    /// smaller suffix never needs to load/allocate its largest ancestors.
    /// This uses the same linear/sRGB reducer as the full-chain upload.
    public func cookOpaque(rgba: [UInt8]) -> [Data]? {
        let base = levels[0]
        guard let cooked = MaterialMipChain.make(width: base.width, height: base.height, rgba: rgba,
            encoding: encoding == .sRGB ? .sRGB : .linear), cooked.count == levels.count else { return nil }
        return cooked.map { Data($0.rgba) }
    }
}

/// One serial-owner adaptive texture slot for opaque color or linear maps.
/// Uses separate complete suffix-chain allocations instead of virtual/sparse
/// textures, so never modifies a texture being sampled by an in-flight frame.
public final class TextureDetailResidency {
    public struct Request: Equatable, Sendable {
        public let contentRevision: UInt64
        public let firstLevel: Int
        fileprivate let owner: UUID
        fileprivate let serial: UInt64
    }

    public enum Rejection: Error, Equatable {
        case unsupportedDevice, invalidLevels, invalidEstimate, staleRequest, allocation, incompatibleGroup
    }

    private final class Generation: @unchecked Sendable {
        let texture: any MTLTexture
        let firstLevel: Int
        let lease: ResourceResidencyLease
        init(texture: any MTLTexture, firstLevel: Int, lease: ResourceResidencyLease) {
            self.texture = texture
            self.firstLevel = firstLevel
            self.lease = lease
        }
    }

    private final class CompletionPin: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: Generation?
        init(_ generation: Generation) { self.generation = generation }
        func finish() { lock.withLock { generation = nil } }
    }

    private let device: any MTLDevice
    private let budget: ResourceResidencyBudget
    public let manifest: TextureDetailManifest
    private let owner = UUID()
    private let stableObservations: Int
    /// Coarsest usable authored suffix. Pressure can never drop beyond it.
    public let maximumFirstLevel: Int
    private var nextSerial: UInt64 = 1
    private var pending: Request?
    private var stableTarget: Int?
    private var observationCount = 0
    private var active: Generation

    public var residentFirstLevel: Int { active.firstLevel }
    public var requestedFirstLevel: Int? { pending?.firstLevel }

    /// Establish the mandatory low-detail suffix before the slot is available.
    /// Upload is synchronous on a serial setup/streaming executor, never the
    /// production draw loop. Caller estimates include the actual live upload
    /// arrays and conservative texture allocation estimate; ledger charges
    /// are not physical Metal residency measurements.
    public init(device: any MTLDevice, budget: ResourceResidencyBudget, manifest: TextureDetailManifest,
                baseFirstLevel: Int, orderedLevels: [Data], residentEstimatedBytes: Int,
                stagingEstimatedBytes: Int, stableObservations: Int = 8) throws {
        guard device.hasUnifiedMemory else { throw Rejection.unsupportedDevice }
        guard (1...120).contains(stableObservations) else { throw Rejection.invalidEstimate }
        self.device = device
        self.budget = budget
        self.manifest = manifest
        self.stableObservations = stableObservations
        maximumFirstLevel = baseFirstLevel
        active = try Self.upload(device: device, budget: budget, manifest: manifest, firstLevel: baseFirstLevel,
                                 orderedLevels: orderedLevels, residentEstimatedBytes: residentEstimatedBytes,
                                 stagingEstimatedBytes: stagingEstimatedBytes)
    }

    /// A different desired level revokes the previous request immediately.
    /// Duplicate or already-active requests do not create work. The consumer
    /// owns independently budgeted source-file loading and cancellation;
    /// request tokens do not retain data or a GPU allocation.
    public func request(firstLevel: Int) -> Request? {
        guard manifest.levels.indices.contains(firstLevel), firstLevel <= maximumFirstLevel else { return nil }
        if firstLevel == active.firstLevel { pending = nil; return nil }
        guard pending?.firstLevel != firstLevel else { return nil }
        pending = nil
        guard nextSerial < UInt64.max else { return nil }
        let request = Request(contentRevision: manifest.contentRevision, firstLevel: firstLevel,
                              owner: owner, serial: nextSerial)
        nextSerial += 1
        pending = request
        return request
    }

    /// Coarsen promptly under pressure. Otherwise require a stable desired
    /// level across multiple observations before loading a new suffix.
    /// Stale loads are invalidated upon a changed consumer demand.
    public func observeDemand(firstLevel: Int, underPressure: Bool) -> Request? {
        guard manifest.levels.indices.contains(firstLevel), firstLevel <= maximumFirstLevel else { return nil }
        if stableTarget != firstLevel {
            stableTarget = firstLevel
            observationCount = 0
            if pending?.firstLevel != firstLevel { pending = nil }
        }
        observationCount = min(stableObservations, observationCount + 1)
        if underPressure && firstLevel < active.firstLevel {
            pending = nil
            observationCount = 0
            return nil
        }
        guard (underPressure && firstLevel > active.firstLevel) || observationCount >= stableObservations else {
            return nil
        }
        return request(firstLevel: firstLevel)
    }

    public func cancel(_ request: Request) {
        guard pending == request else { return }
        pending = nil
    }

    /// Atomically change the active binding only after the full retained
    /// suffix is validated, allocated and admitted. On failure keep the old
    /// generation and token for an explicit retry with bounded estimates.
    public func publish(_ request: Request, orderedLevels: [Data], residentEstimatedBytes: Int,
                        stagingEstimatedBytes: Int) throws {
        try Self.publishGroup([Replacement(slot: self, request: request, orderedLevels: orderedLevels,
            residentEstimatedBytes: residentEstimatedBytes, stagingEstimatedBytes: stagingEstimatedBytes)])
    }

    /// One independently stored suffix of a material's synchronized set.
    /// Caller supplies immutable, already validated content on its serial executor.
    public struct Replacement {
        public let slot: TextureDetailResidency
        public let request: Request
        public let orderedLevels: [Data]
        public let residentEstimatedBytes, stagingEstimatedBytes: Int

        public init(slot: TextureDetailResidency, request: Request, orderedLevels: [Data],
                    residentEstimatedBytes: Int, stagingEstimatedBytes: Int) {
            self.slot = slot
            self.request = request
            self.orderedLevels = orderedLevels
            self.residentEstimatedBytes = residentEstimatedBytes
            self.stagingEstimatedBytes = stagingEstimatedBytes
        }
    }

    /// Prepare a complete material generation (e.g. base color, normal and
    /// roughness) before changing any binding. All slots must share the same
    /// Metal device, ledger and serial owner. No encoding or independent slot
    /// mutation may interleave with this transaction or grouped acquisition.
    /// All candidates stay charged beside the old generation; retirement is
    /// one atomic ledger operation. Failed uploads or retirement leave every
    /// old slot and request intact for retry. Source Data is caller-budgeted.
    public static func publishGroup(_ replacements: [Replacement]) throws {
        guard let first = replacements.first, replacements.count <= 16,
              Set(replacements.map { ObjectIdentifier($0.slot) }).count == replacements.count,
              replacements.allSatisfy({ $0.slot.device === first.slot.device &&
                  $0.slot.budget === first.slot.budget })
        else { throw Rejection.incompatibleGroup }
        guard replacements.allSatisfy({ $0.slot.pending == $0.request &&
            $0.request.owner == $0.slot.owner }) else { throw Rejection.staleRequest }

        var candidates: [Generation] = []
        candidates.reserveCapacity(replacements.count)
        for replacement in replacements {
            let slot = replacement.slot
            candidates.append(try upload(device: slot.device, budget: slot.budget, manifest: slot.manifest,
                firstLevel: replacement.request.firstLevel, orderedLevels: replacement.orderedLevels,
                residentEstimatedBytes: replacement.residentEstimatedBytes,
                stagingEstimatedBytes: replacement.stagingEstimatedBytes))
        }
        guard try first.slot.budget.retireResidents(replacements.map { $0.slot.active.lease })
        else { throw Rejection.staleRequest }
        for (replacement, generation) in zip(replacements, candidates) {
            replacement.slot.active = generation
            replacement.slot.pending = nil
        }
    }

    /// Acquire the current texture for an unsubmitted command. Its returned
    /// texture can be bound directly as an RGBA8 material map. The command
    /// retains the generation (including its ledger lease) through completion.
    /// Never retain/use the naked texture beyond that command's lifetime.
    public func texture(for command: any MTLCommandBuffer) -> (any MTLTexture)? {
        guard command.device === device, command.status == .notEnqueued else { return nil }
        let generation = active
        let pin = CompletionPin(generation)
        command.addCompletedHandler { [pin] _ in pin.finish() }
        return generation.texture
    }

    /// Acquire a coherent set on the same serial owner; order matches slots.
    /// Reject duplicates, wrong command/device/ledger before registering any pins.
    public static func textures(for slots: [TextureDetailResidency], command: any MTLCommandBuffer)
        -> [any MTLTexture]? {
        guard let first = slots.first, slots.count <= 16, command.device === first.device,
              command.status == .notEnqueued,
              Set(slots.map { ObjectIdentifier($0) }).count == slots.count,
              slots.allSatisfy({ $0.device === first.device && $0.budget === first.budget })
        else { return nil }
        let generations = slots.map { $0.active }
        let pins = generations.map(CompletionPin.init)
        command.addCompletedHandler { [pins] _ in pins.forEach { $0.finish() } }
        return generations.map { $0.texture }
    }

    private static func upload(device: any MTLDevice, budget: ResourceResidencyBudget,
                               manifest: TextureDetailManifest, firstLevel: Int, orderedLevels: [Data],
                               residentEstimatedBytes: Int, stagingEstimatedBytes: Int) throws -> Generation {
        guard let logical = manifest.logicalBytes(firstLevel: firstLevel),
              orderedLevels.count == manifest.levels.count - firstLevel,
              zip(manifest.levels[firstLevel...], orderedLevels).allSatisfy({ $0.0.byteCount == $0.1.count })
        else { throw Rejection.invalidLevels }
        let stagingFloor = residentEstimatedBytes.addingReportingOverflow(logical)
        guard residentEstimatedBytes >= logical, !stagingFloor.overflow,
              stagingEstimatedBytes >= stagingFloor.partialValue,
              let staging = ResourceResidencyEstimate(logicalByteCount: logical, estimatedByteCount: stagingEstimatedBytes),
              let resident = ResourceResidencyEstimate(logicalByteCount: logical, estimatedByteCount: residentEstimatedBytes)
        else { throw Rejection.invalidEstimate }
        let lease = try budget.admit(staging, to: .staging)
        let top = manifest.levels[firstLevel]
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: manifest.encoding == .sRGB ? .rgba8Unorm_srgb : .rgba8Unorm,
            width: top.width, height: top.height, mipmapped: orderedLevels.count > 1)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor),
              texture.mipmapLevelCount == orderedLevels.count else { throw Rejection.allocation }
        // Never publish a texture whose reported actual allocation exceeds
        // the already reserved resident estimate. Transient driver allocation
        // on rejection is not itself bounded by this logical ledger.
        guard texture.allocatedSize <= residentEstimatedBytes else { throw Rejection.invalidEstimate }
        for (lod, pair) in zip(manifest.levels[firstLevel...], orderedLevels).enumerated() {
            let (level, bytes) = pair
            bytes.withUnsafeBytes { raw in
                texture.replace(region: MTLRegionMake2D(0, 0, level.width, level.height), mipmapLevel: lod,
                                withBytes: raw.baseAddress!, bytesPerRow: level.width * 4)
            }
        }
        guard try budget.transition(lease, to: .resident, estimate: resident) else { throw Rejection.staleRequest }
        return Generation(texture: texture, firstLevel: firstLevel, lease: lease)
    }
}
