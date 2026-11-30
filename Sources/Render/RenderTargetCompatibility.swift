import Metal
import simd

enum RenderTargetCompatibility {
    static let depthFormat: MTLPixelFormat = .depth32Float

    static func hasCompatibleRenderTargets(_ pass: MTLRenderPassDescriptor,
                                          colorFormat: MTLPixelFormat,
                                          depthFormat: MTLPixelFormat = .depth32Float) -> Bool {
        guard let color = pass.colorAttachments[0].texture,
              let depth = pass.depthAttachment.texture,
              RenderTargetSubresource.supportsActiveLayerCount(pass.renderTargetArrayLength),
              pass.colorAttachments[0].resolveTexture == nil,
              pass.depthAttachment.resolveTexture == nil,
              pass.stencilAttachment.texture == nil,
              color.sampleCount == 1, depth.sampleCount == 1,
              (color.usage.isEmpty || color.usage.contains(.renderTarget)),
              (depth.usage.isEmpty || depth.usage.contains(.renderTarget)),
              color.pixelFormat == colorFormat, depth.pixelFormat == depthFormat,
              isValidSubresource(pass.colorAttachments[0], texture: color),
              isValidSubresource(pass.depthAttachment, texture: depth),
              let colorSize = mipSize(color, level: pass.colorAttachments[0].level),
              let depthSize = mipSize(depth, level: pass.depthAttachment.level),
              colorSize == depthSize,
              pass.renderTargetWidth == 0 || pass.renderTargetWidth == colorSize.x,
              pass.renderTargetHeight == 0 || pass.renderTargetHeight == colorSize.y else { return false }
        for index in 1..<8 where pass.colorAttachments[index].texture != nil
            || pass.colorAttachments[index].resolveTexture != nil { return false }
        return true
    }

    private static func isValidSubresource(_ attachment: MTLRenderPassAttachmentDescriptor,
                                           texture: any MTLTexture) -> Bool {
        RenderTargetSubresource.isValid(textureType: texture.textureType,
                                        arrayLength: texture.arrayLength,
                                        depth: texture.depth,
                                        mipLevelCount: texture.mipmapLevelCount,
                                        level: attachment.level,
                                        slice: attachment.slice,
                                        depthPlane: attachment.depthPlane)
    }

    private static func mipSize(_ texture: any MTLTexture, level: Int) -> SIMD2<Int>? {
        guard level >= 0, level < texture.mipmapLevelCount, texture.width > 0, texture.height > 0 else { return nil }
        return SIMD2(mipDimension(texture.width, level: level), mipDimension(texture.height, level: level))
    }

    private static func mipDimension(_ baseDimension: Int, level: Int) -> Int {
        guard baseDimension > 0, level >= 0 else { return 0 }
        var dimension = baseDimension
        for _ in 0..<level { dimension = max(1, dimension / 2) }
        return dimension
    }
}

enum RenderTargetSubresource {
    static func supportsActiveLayerCount(_ count: Int) -> Bool { count == 0 || count == 1 }

    static func isValid(textureType: MTLTextureType, arrayLength: Int, depth: Int,
                        mipLevelCount: Int, level: Int, slice: Int, depthPlane: Int) -> Bool {
        guard arrayLength >= 0, depth > 0, mipLevelCount > 0,
              level >= 0, level < mipLevelCount, slice >= 0, depthPlane >= 0 else { return false }
        switch textureType {
        case .type1D, .type2D, .type2DMultisample:
            return slice == 0 && depthPlane == 0
        case .type1DArray, .type2DArray, .type2DMultisampleArray:
            return arrayLength > 0 && slice < arrayLength && depthPlane == 0
        case .typeCube:
            return slice < 6 && depthPlane == 0
        case .typeCubeArray:
            let (sliceCount, overflow) = arrayLength.multipliedReportingOverflow(by: 6)
            return !overflow && arrayLength > 0 && slice < sliceCount && depthPlane == 0
        case .type3D:
            guard slice == 0 else { return false }
            return depthPlane < mipDimension(depth, level: level)
        case .typeTextureBuffer:
            return false
        @unknown default:
            return false
        }
    }

    private static func mipDimension(_ baseDimension: Int, level: Int) -> Int {
        var dimension = baseDimension
        for _ in 0..<level { dimension = max(1, dimension / 2) }
        return dimension
    }
}
