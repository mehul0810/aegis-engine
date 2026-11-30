import Foundation
import Metal

public enum SceneSnapshotRenderTargetError: Error, Equatable, Sendable {
    case invalidDimensions
    case unsupportedColorFormat
    case invalidAllocationBudget
    case invalidResidencyBudget
    case allocationBudgetExceeded(limit: Int)
    case residencyBudgetExceeded(limit: Int)
    case allocationFailed
}

/// One immutable, graph-owned scene output generation.
/// The shared residency budget remains charged while the set or either exposed texture is retained.
/// Successful renderer encodes retain this set through command completion.
public final class SceneSnapshotRenderTargetSet: @unchecked Sendable {
    public static let defaultAllocationBudgetBytes = 128 * 1_024 * 1_024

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
    public let colorTexture: any MTLTexture
    public let depthTexture: any MTLTexture

    private let allocation: RenderGraphTextureAllocation
    private let residencyReservation: SceneSnapshotRenderTargetResidencyBudget.Reservation

    public init(device: any MTLDevice, colorPixelFormat: MTLPixelFormat,
                width: Int, height: Int,
                allocationBudgetBytes: Int = SceneSnapshotRenderTargetSet.defaultAllocationBudgetBytes,
                residencyBudget: SceneSnapshotRenderTargetResidencyBudget? = nil) throws {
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
                                          textureDescriptor: depthDescriptor)
        ]
        let passes = [RenderGraphPassDescriptor(identifier: "scene.output",
                                                writes: ["scene.color", "scene.depth"])]

        let plan: RenderGraphPlan
        do {
            plan = try RenderGraphPlan.compile(resources: resources, passes: passes,
                                               allocationBudgetBytes: allocationBudgetBytes)
        } catch RenderGraphError.allocationBudgetExceeded(let limit) {
            throw SceneSnapshotRenderTargetError.allocationBudgetExceeded(limit: limit)
        } catch {
            throw SceneSnapshotRenderTargetError.allocationFailed
        }

        let graphAllocation: RenderGraphTextureAllocation
        var reservation: SceneSnapshotRenderTargetResidencyBudget.Reservation?
        do {
            guard let value = try plan.allocateTextures(device: device, reserveBeforeAllocation: { bytes in
                reservation = try selectedResidencyBudget.reserve(bytes)
            }, reconcileHeapBytes: { bytes in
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
        allocation = graphAllocation
        residencyReservation = reservation
    }

    /// Returns this generation when the extent is unchanged, otherwise allocates a new one.
    /// Both generations can coexist while commands using the old generation complete.
    public func resized(width: Int, height: Int) throws -> SceneSnapshotRenderTargetSet {
        guard width != self.width || height != self.height else { return self }
        return try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: colorPixelFormat,
                                               width: width, height: height,
                                               allocationBudgetBytes: allocationBudgetBytes,
                                               residencyBudget: residencyBudget)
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

    func retainUntilCompleted(by command: any MTLCommandBuffer) {
        command.addCompletedHandler { [self] _ in withExtendedLifetime(self.allocation) {} }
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
