import Foundation
import Metal

public enum SceneSnapshotRenderTargetError: Error, Equatable, Sendable {
    case invalidDimensions
    case unsupportedColorFormat
    case invalidAllocationBudget
    case invalidResidencyBudget
    case allocationBudgetExceeded(limit: Int)
    case residencyBudgetExceeded(limit: Int)
    case sharedResidencyBudgetExceeded
    case allocationFailed
}

/// One immutable, graph-owned scene output generation.
/// The shared residency budget remains charged while the set or either exposed texture is retained.
/// The frame that encodes this set retains it until submission completes or the frame is abandoned.
public final class SceneSnapshotRenderTargetSet: @unchecked Sendable {
    public static let defaultAllocationBudgetBytes = 128 * 1_024 * 1_024

    /// Readings for this generation's Metal heap at the time of observation.
    /// These are separate Metal counters, not process footprint or a measure of
    /// all driver allocations. External Metal users must serialize allocations
    /// against this observation when they require a consistent reading.
    public struct HeapSnapshot: Equatable, Sendable {
        public let heapSizeBytes: Int
        public let usedSizeBytes: Int
        public let currentAllocatedSizeBytes: Int
        public let largestAvailableAllocationBytes: Int
        public let requestedAlignment: Int
        public let plannedHeapBytes: Int
        /// Charge established when this generation was created. Later allocations
        /// made directly by a caller through an exposed Metal heap are not charged.
        public let reservedHeapBytes: Int
    }

    public let device: any MTLDevice
    public let colorPixelFormat: MTLPixelFormat
    public let width: Int
    public let height: Int
    public let allocationBudgetBytes: Int
    /// Shared aggregate accounting for this generation and any sets created by `resized`.
    public let residencyBudget: SceneSnapshotRenderTargetResidencyBudget
    /// Logical bytes from the two texture descriptors, before heap alignment and metadata.
    public let logicalByteCount: Int
    /// The largest device-reported size for the target heap, including device-specific rounding.
    public let allocatedByteCount: Int
    public let plannedHeapByteCount: Int
    /// Largest byte alignment returned by the device for this generation's
    /// texture descriptors during heap planning.
    public var maximumTextureAlignment: Int { allocation.maximumTextureAlignment }
    public let colorTexture: any MTLTexture
    public let depthTexture: any MTLTexture

    let renderGraphSchedule: RenderGraphPassSchedule
    private let presentationTextureDescriptor: RenderGraphTextureDescriptor
    private let allocation: RenderGraphTextureAllocation
    private let residencyReservation: SceneSnapshotRenderTargetResidencyBudget.Reservation

    /// Ask Metal for the largest allocation available at a power-of-two byte
    /// alignment. A small largest allocation may result from alignment or heap
    /// layout, and by itself does not prove fragmentation. Callers can compare
    /// snapshots across resize/recovery while retaining each generation.
    public func heapSnapshot(alignment: Int) -> HeapSnapshot? {
        guard alignment > 0, alignment <= SceneSnapshotRenderTargetResidencyBudget.maximumBytes,
              alignment.nonzeroBitCount == 1 else { return nil }
        let heap = allocation.heap
        return HeapSnapshot(heapSizeBytes: heap.size, usedSizeBytes: heap.usedSize,
                            currentAllocatedSizeBytes: heap.currentAllocatedSize,
                            largestAvailableAllocationBytes: heap.maxAvailableSize(alignment: alignment),
                            requestedAlignment: alignment, plannedHeapBytes: plannedHeapByteCount,
                            reservedHeapBytes: allocatedByteCount)
    }

    public convenience init(device: any MTLDevice, colorPixelFormat: MTLPixelFormat,
                            width: Int, height: Int,
                            allocationBudgetBytes: Int = SceneSnapshotRenderTargetSet.defaultAllocationBudgetBytes,
                            residencyBudget: SceneSnapshotRenderTargetResidencyBudget? = nil) throws {
        try self.init(device: device, colorPixelFormat: colorPixelFormat, width: width, height: height,
                      allocationBudgetBytes: allocationBudgetBytes, residencyBudget: residencyBudget,
                      observingHeapBytes: { _ in })
    }

    private init(device: any MTLDevice, colorPixelFormat: MTLPixelFormat, width: Int, height: Int,
                 allocationBudgetBytes: Int, residencyBudget: SceneSnapshotRenderTargetResidencyBudget?,
                 observingHeapBytes: (Int) -> Void) throws {
        guard (1...RenderGraphTextureDescriptor.maximumDimension).contains(width),
              (1...RenderGraphTextureDescriptor.maximumDimension).contains(height) else {
            throw SceneSnapshotRenderTargetError.invalidDimensions
        }
        guard (1...SceneSnapshotRendererBudget.maximumResourceBytes).contains(allocationBudgetBytes) else {
            throw SceneSnapshotRenderTargetError.invalidAllocationBudget
        }
        let selectedResidencyBudget = try residencyBudget ?? SceneSnapshotRenderTargetResidencyBudget()
        guard let colorFormat = Self.graphFormat(for: colorPixelFormat) else {
            throw SceneSnapshotRenderTargetError.unsupportedColorFormat
        }

        let colorDescriptor = RenderGraphTextureDescriptor(width: width, height: height,
                                                           format: colorFormat, usage: .renderTarget)
        let depthDescriptor = RenderGraphTextureDescriptor(width: width, height: height,
                                                           format: .depth32Float, usage: .renderTarget)
        let presentedDescriptor = RenderGraphTextureDescriptor(width: width, height: height,
                                                               format: colorFormat, usage: .renderTarget)
        guard let colorLogicalBytes = colorDescriptor.logicalByteCount,
              let depthLogicalBytes = depthDescriptor.logicalByteCount else {
            throw SceneSnapshotRenderTargetError.invalidDimensions
        }
        let (logicalBytes, logicalOverflow) = colorLogicalBytes.addingReportingOverflow(depthLogicalBytes)
        guard !logicalOverflow else { throw SceneSnapshotRenderTargetError.invalidDimensions }

        let resources = [
            RenderGraphResourceDescriptor(identifier: "scene.color", allocationByteCount: nil,
                                          textureDescriptor: colorDescriptor),
            RenderGraphResourceDescriptor(identifier: "scene.depth", allocationByteCount: nil,
                                          textureDescriptor: depthDescriptor),
            RenderGraphResourceDescriptor(identifier: "scene.presented", allocationByteCount: nil,
                                          textureDescriptor: presentedDescriptor, isExternalTexture: true)
        ]
        let passes = [
            RenderGraphExecutablePassDescriptor(identifier: "scene.opaque", resourceUses: [
                RenderGraphPassResourceUse("scene.color",
                    storageIntent: .colorAttachment(load: .clear, store: .store)),
                RenderGraphPassResourceUse("scene.depth",
                    storageIntent: .depthAttachment(load: .clear, store: .dontCare))
            ]),
            RenderGraphExecutablePassDescriptor(identifier: "scene.resolve", dependencies: ["scene.opaque"],
                resourceUses: [
                    RenderGraphPassResourceUse("scene.color", storageIntent: .transferSource),
                    RenderGraphPassResourceUse("scene.presented", storageIntent: .transferDestination)
                ])
        ]

        let schedule: RenderGraphPassSchedule
        let plan: RenderGraphPlan
        do {
            schedule = try RenderGraphPassSchedule.compile(resources: resources, passes: passes,
                                                           outputs: ["scene.presented"],
                                                           allocationBudgetBytes: allocationBudgetBytes)
            plan = schedule.graphPlan
        } catch RenderGraphError.allocationBudgetExceeded(let limit) {
            throw SceneSnapshotRenderTargetError.allocationBudgetExceeded(limit: limit)
        } catch {
            throw SceneSnapshotRenderTargetError.allocationFailed
        }

        let graphAllocation: RenderGraphTextureAllocation
        var reservation: SceneSnapshotRenderTargetResidencyBudget.Reservation?
        do {
            guard let value = try plan.allocateTextures(device: device, reserveBeforeAllocation: { bytes in
                observingHeapBytes(bytes)
                reservation = try selectedResidencyBudget.reserve(bytes)
            }, reconcileHeapBytes: { bytes in
                observingHeapBytes(bytes)
                guard let reservation else { throw SceneSnapshotRenderTargetError.allocationFailed }
                try reservation.resize(to: bytes)
            }) else {
                throw SceneSnapshotRenderTargetError.allocationFailed
            }
            graphAllocation = value
        } catch let error as SceneSnapshotRenderTargetError {
            throw error
        } catch RenderGraphError.allocationBudgetExceeded(let limit) {
            throw SceneSnapshotRenderTargetError.allocationBudgetExceeded(limit: limit)
        } catch {
            throw SceneSnapshotRenderTargetError.allocationFailed
        }
        guard let reservation else { throw SceneSnapshotRenderTargetError.allocationFailed }
        guard let colorTexture = graphAllocation.texture(identifier: "scene.color"),
              let depthTexture = graphAllocation.texture(identifier: "scene.depth") else {
            throw SceneSnapshotRenderTargetError.allocationFailed
        }
        reservation.retain(on: colorTexture)
        reservation.retain(on: depthTexture)
        reservation.retain(on: graphAllocation.heap)

        self.device = device
        self.colorPixelFormat = colorPixelFormat
        self.width = width
        self.height = height
        self.allocationBudgetBytes = allocationBudgetBytes
        self.residencyBudget = selectedResidencyBudget
        logicalByteCount = logicalBytes
        allocatedByteCount = graphAllocation.actualHeapBytes
        plannedHeapByteCount = graphAllocation.plannedHeapBytes
        self.colorTexture = colorTexture
        self.depthTexture = depthTexture
        renderGraphSchedule = schedule
        presentationTextureDescriptor = presentedDescriptor
        allocation = graphAllocation
        residencyReservation = reservation
    }

    /// Returns this generation when the extent is unchanged, otherwise allocates a new one.
    /// Both generations can coexist while commands using the old generation complete.
    public func resized(width: Int, height: Int) throws -> SceneSnapshotRenderTargetSet {
        try resized(width: width, height: height, observingHeapBytes: { _ in })
    }

    /// Reports the graph's actual planned and reconciled requirements before each
    /// reservation. The observer is synchronous and cannot change admission.
    package func resized(width: Int, height: Int, observingHeapBytes: (Int) -> Void) throws
        -> SceneSnapshotRenderTargetSet {
        guard width != self.width || height != self.height else {
            observingHeapBytes(max(plannedHeapByteCount, allocatedByteCount))
            return self
        }
        return try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: colorPixelFormat,
                                               width: width, height: height,
                                               allocationBudgetBytes: allocationBudgetBytes,
                                               residencyBudget: residencyBudget,
                                               observingHeapBytes: observingHeapBytes)
    }

    public func makeRenderPassDescriptor(clearColor: MTLClearColor = MTLClearColorMake(0, 0, 0, 1))
        -> MTLRenderPassDescriptor {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = colorTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = clearColor
        pass.depthAttachment.texture = depthTexture
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        return pass
    }

    func hasScheduledOpaqueActions(_ pass: MTLRenderPassDescriptor) -> Bool {
        pass.colorAttachments[0].loadAction == .clear &&
            pass.colorAttachments[0].storeAction == .store &&
            pass.depthAttachment.loadAction == .clear &&
            pass.depthAttachment.storeAction == .dontCare
    }

    func acceptsPresentationTexture(_ texture: any MTLTexture) -> Bool {
        texture !== colorTexture &&
            RenderGraphPresentationTexturePolicy.accepts(storageMode: texture.storageMode,
                                                         usage: texture.usage,
                                                         isFramebufferOnly: texture.isFramebufferOnly) &&
            texture.textureType == .type2D &&
            texture.width == width && texture.height == height &&
            texture.depth == 1 && texture.arrayLength == 1 && texture.mipmapLevelCount == 1 &&
            texture.sampleCount == 1 && texture.pixelFormat == presentationTextureDescriptor.format.metalPixelFormat
    }

    private static func graphFormat(for format: MTLPixelFormat) -> RenderGraphTextureFormat? {
        switch format {
        case .bgra8Unorm_srgb: .bgra8UnormSRGB
        case .rgba8Unorm_srgb: .rgba8UnormSRGB
        case .rgba16Float: .rgba16Float
        default: nil
        }
    }
}

enum RenderGraphPresentationTexturePolicy {
    static func accepts(storageMode: MTLStorageMode, usage: MTLTextureUsage,
                        isFramebufferOnly: Bool) -> Bool {
        !isFramebufferOnly && storageMode != .memoryless && usage.contains(.renderTarget)
    }
}
