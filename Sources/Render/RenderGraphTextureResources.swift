import Foundation
import Metal

enum RenderGraphTextureFormat: Equatable, Sendable {
    case bgra8UnormSRGB
    case rgba8Unorm
    case rgba8UnormSRGB
    case rgba16Float
    case rgba32Float
    case r16Uint
    case depth32Float

    var bytesPerPixel: Int {
        switch self {
        case .bgra8UnormSRGB, .rgba8Unorm, .rgba8UnormSRGB, .depth32Float: 4
        case .rgba16Float: 8
        case .rgba32Float: 16
        case .r16Uint: 2
        }
    }

    var metalPixelFormat: MTLPixelFormat {
        switch self {
        case .bgra8UnormSRGB: .bgra8Unorm_srgb
        case .rgba8Unorm: .rgba8Unorm
        case .rgba8UnormSRGB: .rgba8Unorm_srgb
        case .rgba16Float: .rgba16Float
        case .rgba32Float: .rgba32Float
        case .r16Uint: .r16Uint
        case .depth32Float: .depth32Float
        }
    }
}

struct RenderGraphTextureUsage: OptionSet, Equatable, Sendable {
    let rawValue: UInt8

    static let renderTarget = Self(rawValue: 1 << 0)
    static let shaderRead = Self(rawValue: 1 << 1)
    static let known = renderTarget.union(shaderRead)
}

/// Supported graph-owned targets are private, tracked, single-sample 2D textures with one mip.
/// Add a descriptor field only when a graph consumer needs and validates that Metal feature.
struct RenderGraphTextureDescriptor: Equatable, Sendable {
    static let maximumDimension = 16_384

    let width: Int
    let height: Int
    let format: RenderGraphTextureFormat
    let usage: RenderGraphTextureUsage

    var logicalByteCount: Int? {
        guard isValid else { return nil }
        let (pixels, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (bytes, byteOverflow) = pixels.multipliedReportingOverflow(by: format.bytesPerPixel)
        guard !pixelOverflow, !byteOverflow else { return nil }
        return bytes
    }

    var isValid: Bool {
        guard (1...Self.maximumDimension).contains(width),
              (1...Self.maximumDimension).contains(height),
              !usage.isEmpty, usage.rawValue & ~RenderGraphTextureUsage.known.rawValue == 0
        else { return false }
        if format == .depth32Float && !usage.contains(.renderTarget) { return false }
        return true
    }

    func makeMetalDescriptor() -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format.metalPixelFormat,
                                                                   width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.hazardTrackingMode = .tracked
        var metalUsage: MTLTextureUsage = []
        if usage.contains(.renderTarget) { metalUsage.insert(.renderTarget) }
        if usage.contains(.shaderRead) { metalUsage.insert(.shaderRead) }
        descriptor.usage = metalUsage
        return descriptor
    }

    func matches(_ texture: any MTLTexture) -> Bool {
        texture.textureType == .type2D && texture.width == width && texture.height == height
            && texture.depth == 1 && texture.arrayLength == 1 && texture.mipmapLevelCount == 1
            && texture.sampleCount == 1 && texture.pixelFormat == format.metalPixelFormat
            && texture.storageMode == .private && texture.hazardTrackingMode == .tracked
            && texture.usage == makeMetalDescriptor().usage
    }
}

struct RenderGraphTextureAllocation {
    let heap: any MTLHeap
    let textures: [String: any MTLTexture]
    let plannedHeapBytes: Int
    let actualHeapBytes: Int
    let maximumTextureAlignment: Int

    func texture(identifier: String) -> (any MTLTexture)? { textures[identifier] }
}

extension RenderGraphPlan {
    /// Preflights Metal's device-specific heap sizes and creates all graph-owned textures
    /// in a tracked heap. Resources remain non-aliasable and live as long as this allocation.
    func allocateTextures(device: any MTLDevice,
                          reserveBeforeAllocation: (Int) throws -> Void = { _ in },
                          reconcileHeapBytes: (Int) throws -> Void = { _ in })
        throws -> RenderGraphTextureAllocation? {
        guard !textureDescriptors.isEmpty else { return nil }

        let entries = try textureDescriptors.keys.sorted().map {
            identifier -> (identifier: String, textureDescriptor: RenderGraphTextureDescriptor,
                           metalDescriptor: MTLTextureDescriptor, size: Int, alignment: Int) in
            guard let textureDescriptor = textureDescriptors[identifier],
                  let logicalBytes = textureDescriptor.logicalByteCount else {
                throw RenderGraphError.invalidTextureDescriptor(identifier)
            }
            let metalDescriptor = textureDescriptor.makeMetalDescriptor()
            let sizeAndAlign = device.heapTextureSizeAndAlign(descriptor: metalDescriptor)
            guard sizeAndAlign.size > 0, sizeAndAlign.align > 0 else {
                throw RenderGraphError.invalidTextureHeapSize(identifier)
            }
            guard sizeAndAlign.size >= logicalBytes else {
                throw RenderGraphError.invalidTextureHeapSize(identifier)
            }
            return (identifier, textureDescriptor, metalDescriptor, sizeAndAlign.size, sizeAndAlign.align)
        }

        guard let plannedHeapBytes = RenderGraphTextureAllocationMath.plannedHeapBytes(
            entries.map { ($0.size, $0.alignment) }
        ) else {
            throw RenderGraphError.allocationOverflow
        }
        guard let plannedTotalBytes = RenderGraphTextureAllocationMath.combinedTotal(
            declaredNonTextureAllocationByteCount, plannedHeapBytes
        ) else { throw RenderGraphError.allocationOverflow }
        guard plannedTotalBytes <= allocationBudgetBytes else {
            throw RenderGraphError.allocationBudgetExceeded(limit: allocationBudgetBytes)
        }
        try reserveBeforeAllocation(plannedHeapBytes)

        let heapDescriptor = MTLHeapDescriptor()
        heapDescriptor.size = plannedHeapBytes
        heapDescriptor.storageMode = .private
        heapDescriptor.hazardTrackingMode = .tracked
        heapDescriptor.type = .automatic
        guard let heap = device.makeHeap(descriptor: heapDescriptor) else {
            throw RenderGraphError.textureAllocationFailed("render graph heap")
        }
        let emptyHeapBytes = max(heap.size, max(heap.usedSize, heap.currentAllocatedSize))
        guard let heapAndReservedBytes = RenderGraphTextureAllocationMath.combinedTotal(
            declaredNonTextureAllocationByteCount, emptyHeapBytes
        ), heapAndReservedBytes <= allocationBudgetBytes else {
            throw RenderGraphError.allocationBudgetExceeded(limit: allocationBudgetBytes)
        }
        try reconcileHeapBytes(emptyHeapBytes)

        var textures: [String: any MTLTexture] = [:]
        textures.reserveCapacity(entries.count)
        for (identifier, textureDescriptor, metalDescriptor, _, _) in entries {
            guard let texture = heap.makeTexture(descriptor: metalDescriptor), textureDescriptor.matches(texture) else {
                throw RenderGraphError.textureAllocationFailed(identifier)
            }
            textures[identifier] = texture
        }

        let actualHeapBytes = max(heap.size, max(heap.usedSize, heap.currentAllocatedSize))
        guard let actualTotalBytes = RenderGraphTextureAllocationMath.combinedTotal(
            declaredNonTextureAllocationByteCount, actualHeapBytes
        ), actualTotalBytes <= allocationBudgetBytes else {
            throw RenderGraphError.allocationBudgetExceeded(limit: allocationBudgetBytes)
        }
        try reconcileHeapBytes(actualHeapBytes)
        return RenderGraphTextureAllocation(heap: heap, textures: textures,
                                            plannedHeapBytes: plannedHeapBytes, actualHeapBytes: actualHeapBytes,
                                            maximumTextureAlignment: entries.reduce(0) { max($0, $1.alignment) })
    }

}

enum RenderGraphTextureAllocationMath {
    static func aligned(_ size: Int, to alignment: Int) -> Int? {
        guard size > 0, alignment > 0 else { return nil }
        let remainder = size % alignment
        guard remainder != 0 else { return size }
        let (alignedSize, overflow) = size.addingReportingOverflow(alignment - remainder)
        return overflow ? nil : alignedSize
    }

    static func plannedHeapBytes(_ allocations: [(size: Int, alignment: Int)]) -> Int? {
        var cursor = 0
        for allocation in allocations {
            guard allocation.size > 0, allocation.alignment > 0,
                  let offset = alignedOffset(cursor, to: allocation.alignment) else { return nil }
            let (end, overflow) = offset.addingReportingOverflow(allocation.size)
            guard !overflow else { return nil }
            cursor = end
        }
        return cursor
    }

    static func combinedTotal(_ reservedBytes: Int, _ allocationBytes: Int) -> Int? {
        guard reservedBytes >= 0, allocationBytes >= 0 else { return nil }
        let (total, overflow) = reservedBytes.addingReportingOverflow(allocationBytes)
        return overflow ? nil : total
    }

    private static func alignedOffset(_ offset: Int, to alignment: Int) -> Int? {
        guard offset >= 0, alignment > 0 else { return nil }
        let remainder = offset % alignment
        guard remainder != 0 else { return offset }
        let (alignedOffset, overflow) = offset.addingReportingOverflow(alignment - remainder)
        return overflow ? nil : alignedOffset
    }
}
