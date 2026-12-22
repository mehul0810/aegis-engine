import Metal

/// Serial, opt-in output correction for a 2x temporal scaler. Does not write
/// into the scaler's history. Consume the result on the same retaining command.
/// Use one pass per view, reset with the scaler and recreate after abandonment.
public final class HDRTemporalRevealPass {
    public enum Failure: Error, Equatable { case invalidExtent, budget, allocation }
    public let logicalTextureBytes: Int
    private let output, history: any MTLTexture
    private let pipeline, storeHistory: any MTLComputePipelineState
    private var previous: (any MTLCommandBuffer)?
    private var previousJitter: SIMD2<Float>?

    public init(device: any MTLDevice, inputWidth: Int, inputHeight: Int, maximumTextureBytes: Int) throws {
        guard (1...2048).contains(inputWidth), (1...2048).contains(inputHeight) else { throw Failure.invalidExtent }
        logicalTextureBytes = inputWidth * inputHeight * 33
        guard logicalTextureBytes <= maximumTextureBytes else { throw Failure.budget }
        func make(_ format: MTLPixelFormat, _ scale: Int, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: inputWidth * scale,
                                                               height: inputHeight * scale, mipmapped: false)
            info.storageMode = .private
            info.usage = usage
            guard let texture = device.makeTexture(descriptor: info) else { throw Failure.allocation }
            return texture
        }
        output = try make(.rgba16Float, 2, [.shaderRead, .shaderWrite])
        history = try make(.r8Uint, 1, [.shaderRead, .shaderWrite])
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        let library = try device.makeLibrary(source: Self.kernel, options: options)
        guard let function = library.makeFunction(name: "resolveReveal") else { throw Failure.allocation }
        pipeline = try device.makeComputePipelineState(function: function)
        guard let store = library.makeFunction(name: "storeReveal") else { throw Failure.allocation }
        storeHistory = try device.makeComputePipelineState(function: store)
    }

    /// Linear HDR input and reconstruction, standard [0,1] depth32, binary R8 mask and
    /// unjittered current-to-previous motion in input pixels (+right, +down).
    /// Shift is the current raster jitter in the same units. All inputs must
    /// support shader reads. Supply a standalone reconstruction texture, never
    /// the prior output or a view of it. After a failed admission the next frame bypasses.
    public func encode(source: any MTLTexture, reconstructed: any MTLTexture, motion: any MTLTexture,
                       reactive: any MTLTexture, depth: any MTLTexture, jitter: SIMD2<Float>, reset: Bool,
                       command: any MTLCommandBuffer) -> (any MTLTexture)? {
        let prior = previousJitter
        previousJitter = nil
        let width = history.width, height = history.height
        func valid(_ texture: any MTLTexture, _ format: MTLPixelFormat, _ scale: Int = 1) -> Bool {
            texture.device === output.device && texture !== output && texture.textureType == .type2D &&
            texture.pixelFormat == format && texture.width == width * scale && texture.height == height * scale &&
            texture.sampleCount == 1 && !texture.isFramebufferOnly && texture.usage.contains(.shaderRead) &&
            texture.hazardTrackingMode != .untracked
        }
        guard previous == nil || previous?.status == .completed || previous?.status == .error,
              command.device === output.device, command.retainedReferences, command.status == .notEnqueued,
              abs(jitter.x) <= 0.5, abs(jitter.y) <= 0.5,
              // A same-format view can alias the writable output under another identity.
              reconstructed.parent == nil,
              valid(source, .rgba16Float), valid(reconstructed, .rgba16Float, 2),
              valid(motion, .rg16Float), valid(reactive, .r8Unorm), valid(depth, .depth32Float) else { return nil }
        let bypass = reset || previous?.status != .completed || prior == nil
        let old = prior ?? jitter
        var shifts = SIMD4<Float>(jitter.x, jitter.y, old.x, old.y)
        // A reset mask may be all ones. Never propagate it into the next image.
        var mode: UInt32 = bypass ? 0 : (hasMask ? 2 : 1)
        guard let encoder = command.makeComputeCommandEncoder() else { return nil }
        encoder.label = "HDR local reveal correction"
        encoder.setComputePipelineState(pipeline)
        encoder.setTextures([source, reconstructed, motion, reactive, history, output, depth], range: 0..<7)
        encoder.setBytes(&shifts, length: 16, index: 0)
        encoder.setBytes(&mode, length: 4, index: 1)
        encoder.dispatchThreadgroups(MTLSize(width: (output.width+7)/8, height: (output.height+7)/8, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        previous = command
        if !bypass {
            guard let save = command.makeComputeCommandEncoder() else { return nil }
            save.setComputePipelineState(storeHistory)
            save.setTextures([reactive, depth, history], range: 0..<3)
            save.dispatchThreadgroups(MTLSize(width: (width+7)/8, height: (height+7)/8, depth: 1),
                                      threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            save.endEncoding()
        }
        hasMask = !bypass
        previousJitter = jitter
        return output
    }

    private var hasMask = false
    private static let kernel = """
    #include <metal_stdlib>
    using namespace metal;
    // Zero means no reactive sample. Ten bins per octave of inverse
    // distance leave space for the entire depth32 range near the far plane.
    uint depthBin(float z) {
        if (!isfinite(z) || z < 0.f || z > 1.f) return 0;
        return 1u + uint(-10.f * log2(max(1.f-z,0x1p-24f)));
    }
    // A thin edge has too little current-frame support for spatial
    // replacement. Leave it to the scaler's reactive path.
    bool supported(texture2d<half,access::read> mask, uint2 p) {
        if (mask.read(p).r <= 0.5h) return false;
        int2 limit = int2(mask.get_width(),mask.get_height()) - 1;
        uint votes = 0;
        for (int y = -1; y <= 1; ++y)
            for (int x = -1; x <= 1; ++x)
                votes += mask.read(uint2(clamp(int2(p)+int2(x,y),int2(0),limit))).r > 0.5h;
        return votes >= 5;
    }
    kernel void storeReveal(texture2d<half,access::read> mask [[texture(0)]],
        depth2d<float,access::read> depth [[texture(1)]], texture2d<uint,access::write> history [[texture(2)]],
        uint2 p [[thread_position_in_grid]]) {
        if (p.x >= mask.get_width() || p.y >= mask.get_height()) return;
        history.write(uint4(supported(mask,p) ? depthBin(depth.read(p)) : 0u),p);
    }
    kernel void resolveReveal(texture2d<float,access::sample> input [[texture(0)]],
        texture2d<half,access::read> raw [[texture(1)]], texture2d<half,access::read> motion [[texture(2)]],
        texture2d<half,access::read> mask [[texture(3)]], texture2d<uint,access::read> prior [[texture(4)]],
        texture2d<half,access::write> output [[texture(5)]], constant float4& shifts [[buffer(0)]],
        depth2d<float,access::read> depth [[texture(6)]], constant uint& mode [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= output.get_width() || p.y >= output.get_height()) return;
        half4 temporal = raw.read(p);
        if (!mode) { output.write(temporal,p); return; }
        float2 size = float2(input.get_width(),input.get_height());
        float2 center = (float2(p)+0.5f)*0.5f;
        float2 uv = center + shifts.xy;
        uint2 q = uint2(clamp(uv,0.f,size-1.f));
        bool exposed = supported(mask,q);
        float2 old = center + float2(motion.read(q).xy) + shifts.zw;
        bool recovering = false;
        if (mode == 2 && all(isfinite(old)) && all(old >= 0.f) && all(old < size)) {
            uint last = prior.read(uint2(old)).r;
            if (last != 0) {
                uint now = depthBin(depth.read(q));
                recovering = now != 0 && abs(int(now)-int(last)) <= 1;
            }
        }
        if (!exposed && !recovering) { output.write(temporal,p); return; }

        constexpr sampler linearPixel(coord::pixel, address::clamp_to_edge, filter::linear);
        float3 current = input.sample(linearPixel,uv).rgb;
        float3 result;
        if (recovering) {
            // Repeated rejections include persistent high-contrast edges.
            // Retain more of the scaler's own reactive reconstruction there.
            result = mix(current, float3(temporal.rgb), exposed ? 0.75f : 0.5f);
        } else {
            // At a texel center bilinear filtering adds no softness.
            // Fade the high-pass term in with the interpolation variance.
            float2 fraction = fract(uv - 0.5f);
            float2 variance = fraction * (1.f - fraction);
            float weight = 4.f * max(variance.x, variance.y);
            // Compensate for bilinear softening without introducing extrema.
            float3 l = input.sample(linearPixel,uv+float2(-1,0)).rgb;
            float3 r = input.sample(linearPixel,uv+float2(1,0)).rgb;
            float3 u = input.sample(linearPixel,uv+float2(0,-1)).rgb;
            float3 d = input.sample(linearPixel,uv+float2(0,1)).rgb;
            float3 detail = (current - (l+r+u+d)*0.25f) * weight;
            result = clamp(current + detail*0.125f, min(current,min(min(l,r),min(u,d))),
                           max(current,max(max(l,r),max(u,d))));
        }
        output.write(half4(half3(result),temporal.a),p);
    }
    """
}
