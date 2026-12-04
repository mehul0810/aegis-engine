import AegisCore
import Metal

/// Version 1 of the generic snapshot material texture contract.
///
/// Uploaded RGBA8 material images receive a complete floor-halved mip chain down to 1×1.
/// sRGB color is reduced in linear light by `MaterialMipChain`; linear maps and alpha are
/// averaged as linear values. The matching sampler uses normalized UVs, clamp-to-edge,
/// linear texel filtering, and linear interpolation between mip levels.
enum SceneSnapshotMaterialTexturePolicyV1 {
    static let version = 1

    static func usesMipChain(width: Int, height: Int) -> Bool {
        width > 1 || height > 1
    }

    static func mipDimensions(width: Int, height: Int) -> [(width: Int, height: Int)]? {
        guard (1...SceneMesh.BaseColor.maximumDimension).contains(width),
              (1...SceneMesh.BaseColor.maximumDimension).contains(height) else { return nil }

        var result: [(width: Int, height: Int)] = [(width, height)]
        var currentWidth = width
        var currentHeight = height
        while currentWidth > 1 || currentHeight > 1 {
            currentWidth = max(1, currentWidth / 2)
            currentHeight = max(1, currentHeight / 2)
            result.append((currentWidth, currentHeight))
        }
        return result
    }

    static func logicalRGBA8ByteCount(width: Int, height: Int) -> Int? {
        guard let dimensions = mipDimensions(width: width, height: height) else { return nil }
        var total = 0
        for level in dimensions {
            let pixels = level.width.multipliedReportingOverflow(by: level.height)
            guard !pixels.overflow else { return nil }
            let bytes = pixels.partialValue.multipliedReportingOverflow(by: 4)
            guard !bytes.overflow else { return nil }
            let sum = total.addingReportingOverflow(bytes.partialValue)
            guard !sum.overflow else { return nil }
            total = sum.partialValue
        }
        return total
    }

    static func samplerDescriptor() -> MTLSamplerDescriptor {
        let descriptor = MTLSamplerDescriptor()
        descriptor.normalizedCoordinates = true
        descriptor.sAddressMode = .clampToEdge
        descriptor.tAddressMode = .clampToEdge
        descriptor.minFilter = .linear
        descriptor.magFilter = .linear
        descriptor.mipFilter = .linear
        return descriptor
    }
}
