import Metal

/// One immutable generation of 16 read-only 2D color slots. Use a fresh table
/// for replacement and keep each generation alive through command completion.
/// The caller owns the textures and must not overwrite in-flight contents.
public final class MaterialTextureBindings {
    public let textures: [any MTLTexture]
    private let arguments: (any MTLBuffer)?
    public var isIndexed: Bool { arguments != nil }
    public var argumentBytes: Int { arguments?.allocatedSize ?? 0 }

    /// Direct binding is the default and fallback. The indexed ABI is a
    /// fragment buffer at index zero containing 16 texture2d<float> at IDs 0...15.
    public init?(_ textures: [any MTLTexture], device: any MTLDevice, preferIndexed: Bool = false) {
        guard textures.count == 16, textures.allSatisfy({
            $0.device === device && $0.textureType == .type2D && $0.storageMode != .memoryless &&
            ($0.usage.isEmpty || $0.usage.contains(.shaderRead)) &&
            [.rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb].contains($0.pixelFormat)
        }) else { return nil }
        self.textures = textures
        guard preferIndexed, device.argumentBuffersSupport == .tier2 else {
            arguments = nil
            return
        }
        let layout = MTLArgumentDescriptor()
        layout.index = 0
        layout.arrayLength = 16
        layout.dataType = .texture
        layout.textureType = .type2D
        layout.access = .readOnly
        guard let encoder = device.makeArgumentEncoder(arguments: [layout]),
              (1...65536).contains(encoder.encodedLength),
              let buffer = device.makeBuffer(length: encoder.encodedLength, options: .storageModeShared) else {
            arguments = nil
            return
        }
        encoder.setArgumentBuffer(buffer, offset: 0)
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(texture, index: index)
        }
        arguments = buffer
    }

    /// False leaves the encoder unchanged. Select a compatible pipeline before drawing.
    public func bindIndexed(to encoder: any MTLRenderCommandEncoder) -> Bool {
        guard let arguments, encoder.device === arguments.device else { return false }
        encoder.setFragmentBuffer(arguments, offset: 0, index: 0)
        for texture in textures {
            encoder.useResource(texture, usage: .read, stages: .fragment)
        }
        return true
    }
}
