import Metal
import simd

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

    public convenience init(device: any MTLDevice, inputWidth: Int, inputHeight: Int, maximumTextureBytes: Int) throws {
        try self.init(device: device, inputWidth: inputWidth, inputHeight: inputHeight,
                      maximumTextureBytes: maximumTextureBytes, planarLighting: false)
    }

    package init(device: any MTLDevice, inputWidth: Int, inputHeight: Int, maximumTextureBytes: Int,
                 planarLighting: Bool) throws {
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
        if planarLighting { options.preprocessorMacros = ["PLANAR_LIGHTING": NSNumber(value: 1)] }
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
        encode(source: source, reconstructed: reconstructed, motion: motion, reactive: reactive, depth: depth,
               jitter: jitter, reset: reset, command: command, receiver: nil, viewProjection: matrix_identity_float4x4)
    }

    func encode(source: any MTLTexture, reconstructed: any MTLTexture, motion: any MTLTexture,
                       reactive: any MTLTexture, depth: any MTLTexture, jitter: SIMD2<Float>, reset: Bool,
                       command: any MTLCommandBuffer, receiver: SceneSnapshotSkinShadowPass.Receiver?,
                       viewProjection: simd_float4x4) -> (any MTLTexture)? {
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
        // Bind a valid depth texture even for the no-shadow variant.
        var transform = receiver.map { $0.projection * viewProjection.inverse } ?? matrix_identity_float4x4
        var parameters = receiver?.parameters ?? .zero
        encoder.setTexture(receiver?.texture ?? depth, index: 7)
        encoder.setBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 2)
        encoder.setBytes(&parameters, length: MemoryLayout<SIMD4<Float>>.stride, index: 3)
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
    // Integrate the linear reconstruction over a half-texel output pixel.
    // For offset t from the nearest input center, the right tent contributes
    // the mean of max(0,x) over [t-1/4,t+1/4]. The left tent is symmetric.
    float tentRight(float t) {
        float a = max(0.f,t+0.25f);
        float b = max(0.f,t-0.25f);
        return a*a-b*b;
    }
    float3 footprintWeights(float t) {
        float l = tentRight(-t), r = tentRight(t);
        return float3(l,1.f-l-r,r);
    }
    struct TapBounds {
        float nearZ = 1.f, farZ = 0.f;
        float2 vmin = float2(65504.f), vmax = float2(-65504.f);
        float3 low = float3(65504.f), high = float3(-65504.f);

        void include(float z, float2 velocity, float3 color) {
            nearZ = min(nearZ,z);
            farZ = max(farZ,z);
            vmin = min(vmin,velocity);
            vmax = max(vmax,velocity);
            low = min(low,color);
            high = max(high,color);
        }
        bool hasStep() const { return farZ-nearZ > (1.f-nearZ)/64.f; }
        bool shallow() const { return depthBin(farZ) <= depthBin(nearZ)+1; }
    };

    // Exact texel centers need no interpolation. At a half step, a
    // half-texel of motion can replace the entire output pixel.
    float movingBlend(float2 uv, float2 velocity) {
        float2 f = fract(uv-0.5f);
        float2 variance = f*(1.f-f);
        return 4.f*max(variance.x,variance.y)*smoothstep(0.f,0.5f,length(velocity));
    }
    // Only consider the footprint after the existing mask or depth-matched
    // recovery admits this pixel. Measure how much of the depth range is
    // actually crossed by the bilinear sample, separately from its box.
    bool resolveEdge(texture2d<float,access::sample> input, depth2d<float,access::read> depth,
                     texture2d<half,access::read> motion, float2 uv, float3 current,
                     float3 temporal, thread float3& result) {
        int2 limit = int2(input.get_width(),input.get_height()) - 1;
        int2 base = int2(floor(uv));
        float2 offset = fract(uv)-0.5f;
        float3 wx = footprintWeights(offset.x), wy = footprintWeights(offset.y);
        TapBounds box, point;
        float3 integral = 0.f;
        float mean = 0.f, square = 0.f;
        float center = depth.read(uint2(clamp(base,int2(0),limit)));
        for (int y = 0; y < 3; ++y) {
            for (int x = 0; x < 3; ++x) {
                float w = wx[x]*wy[y];
                if (w <= 0.f) continue;
                int2 delta = int2(x-1,y-1);
                uint2 tap = uint2(clamp(base+delta,int2(0),limit));
                float z = depth.read(tap);
                float2 velocity = float2(motion.read(tap).xy);
                if (!isfinite(z) || z < 0.f || z > 1.f || !all(isfinite(velocity))) return false;
                float3 color = input.read(tap).rgb;
                box.include(z,velocity,color);
                integral += color*w;
                // Center the moments to avoid cancellation near the far plane.
                float2 weights = max(0.f,1.f-abs(float2(delta)-offset));
                float weight = weights.x*weights.y;
                if (weight > 0.f) point.include(z,velocity,color);
                mean += weight*(z-center);
                square += weight*(z-center)*(z-center);
            }
        }
        if (!box.hasStep()) return false;
        // A third layer can touch the box without contributing to the
        // point sample. Keep it out of the shallow step's color bounds.
        TapBounds taps = point.hasStep() && point.shallow() ? point : box;
        float span = taps.farZ-taps.nearZ;
        float spread = length(taps.vmax-taps.vmin);
        float confidence = 1.f-smoothstep(3.f,5.f,spread);
        if (taps.shallow()) {
            // A shallow step can be smaller than a history bin. At most
            // span²/4 variance is possible for a bounded distribution.
            float coverage = saturate(4.f*(square-mean*mean)/(span*span));
            float gain = confidence*(0.5f+0.5f*coverage);
            // The nearest velocity to zero in the motion bounds gives
            // a lower bound on common drift. Retain at least 7/8 of gain.
            float2 drift = max(max(taps.vmin,-taps.vmax),0.f);
            gain *= 1.f-0.125f*movingBlend(uv,drift);
            result = clamp(mix(current,temporal,gain),taps.low,taps.high);
        } else {
            // Project onto the current-frame segment without extrapolation.
            float3 delta = integral-current;
            float energy = dot(delta,delta);
            float agreement = dot(temporal-current,delta);
            float amount = energy > 1e-10f ? saturate(agreement/energy) : 0.f;
            // Reduce coverage transfer even before the hard cutoff when
            // relative travel approaches the diagonal of the 3x3 taps.
            float attenuation = rsqrt(1.f+spread*spread/8.f);
            result = current+confidence*attenuation*amount*delta;
        }
        return true;
    }
    kernel void storeReveal(texture2d<half,access::read> mask [[texture(0)]],
        depth2d<float,access::read> depth [[texture(1)]], texture2d<uint,access::write> history [[texture(2)]],
        uint2 p [[thread_position_in_grid]]) {
        if (p.x >= mask.get_width() || p.y >= mask.get_height()) return;
        history.write(uint4(supported(mask,p) ? depthBin(depth.read(p)) : 0u),p);
    }
    // Bilinear shadow comparison is an edge guide only. Shading, including
    // blocker filtering, remains in the opaque pass.
    float visibilityAt(float2 pixel, float z, float2 size, float4x4 transform,
                       float bias, depth2d<float> map) {
        float2 ndc = (pixel/size-0.5f)*float2(2.f,-2.f);
        float4 h = transform * float4(ndc,z,1.f);
        if (!all(isfinite(h)) || h.w <= 0.f) return 1.f;
        float3 p = h.xyz/h.w;
        float2 uv = p.xy*float2(0.5f,-0.5f)+0.5f;
        if (any(uv < 0.f) || any(uv > 1.f) || p.z < 0.f || p.z > 1.f) return 1.f;
        constexpr sampler cmp(coord::normalized,address::clamp_to_edge,filter::linear,compare_func::less_equal);
        return map.sample_compare(cmp,uv,p.z-bias);
    }
    kernel void resolveReveal(texture2d<float,access::sample> input [[texture(0)]],
        texture2d<half,access::read> raw [[texture(1)]], texture2d<half,access::read> motion [[texture(2)]],
        texture2d<half,access::read> mask [[texture(3)]], texture2d<uint,access::read> prior [[texture(4)]],
        depth2d<float> shadow [[texture(7)]], constant float4x4& transform [[buffer(2)]],
        constant float4& parameters [[buffer(3)]],
        texture2d<half,access::write> output [[texture(5)]], constant float4& shifts [[buffer(0)]],
        depth2d<float,access::read> depth [[texture(6)]], constant uint& mode [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x >= output.get_width() || p.y >= output.get_height()) return;
        half4 temporal = raw.read(p);
        if (!mode) { output.write(temporal,p); return; }
        float2 size = float2(input.get_width(),input.get_height());
        float2 center = (float2(p)+0.5f)*0.5f;
        float2 uv = center + shifts.xy;
        uint2 q = uint2(clamp(uv,0.f,size-1.f));
        constexpr sampler linearPixel(coord::pixel, address::clamp_to_edge, filter::linear);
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
    #ifdef PLANAR_LIGHTING
        // A moving shadow can change irradiance without a depth rejection.
        // Device depth is affine across a projected plane. Avoid silhouettes
        // and sky, and retain small differences from temporal antialiasing.
        if (all(q > 0u) && all(q+1u < uint2(size))) {
            float z = depth.read(q);
            // Validate the diagonal as well as both axial pairs. A depth
            // ramp can end at the clear value and still have zero curvature.
            int2 side = select(int2(-1),int2(1),fract(uv) >= 0.5f);
            int2 dx = int2(side.x,0), dy = int2(0,side.y);
            float4 taps = float4(z, depth.read(uint2(int2(q)+dx)), depth.read(uint2(int2(q)+dy)),
                                 depth.read(uint2(int2(q)+side)));
            float2 opposite = float2(depth.read(uint2(int2(q)-dx)),depth.read(uint2(int2(q)-dy)));
            float2 curvature = taps.yz + opposite - 2.f*z;
            float diagonal = taps.w + z - taps.y - taps.z;
            if (all(taps >= 0.f) && all(taps < 1.f) && all(opposite >= 0.f) && all(opposite < 1.f)
                && all(abs(curvature) <= 0.000001f) && abs(diagonal) <= 0.000001f) {
                // Hermite weights sharpen the bilinear footprint while keeping
                // the estimate within its four current samples.
                float2 f = fract(uv-0.5f);
                float2 sampleAt = uv + (smoothstep(0.f,1.f,f)-f);
                float3 live = input.sample(linearPixel,sampleAt).rgb;
                if (parameters.y > 0.f) {
                    float2 delta = uv-(float2(q)+0.5f);
                    float2 slope = (taps.yz-z)*float2(side);
                    float target = visibilityAt(center,z+dot(delta,slope),size,transform,parameters.x,shadow);
                    float2 origin = float2(q)+0.5f-shifts.xy;
                    float3 sum = 0.f;
                    float weight = 0.f;
                    float low = 1.f, high = 0.f;
                    float2 t = smoothstep(0.f,1.f,abs(delta));
                    for (int i = 0; i < 4; ++i) {
                        int2 offset = int2(i&1,i>>1)*side;
                        float v = visibilityAt(origin+float2(offset),taps[i],size,transform,parameters.x,shadow);
                        low = min(low,v);
                        high = max(high,v);
                        float agreement = 1.f-abs(target-v);
                        float w = ((i&1) ? t.x : 1.f-t.x)*((i&2) ? t.y : 1.f-t.y)*agreement*agreement;
                        sum += input.read(uint2(int2(q)+offset)).rgb*w;
                        weight += w;
                    }
                    // Uniform visibility carries no edge information. Keep
                    // the original hardware-filtered value bit for bit.
                    if (high > low && weight > 0.001f) live = sum/weight;
                }
                float3 tolerance = max(abs(live)*0.0025f,0.0001f);
                float3 bounded = clamp(float3(temporal.rgb),live-tolerance,live+tolerance);
                output.write(half4(half3(bounded),temporal.a),p);
                return;
            }
        }
    #endif
        if (!exposed && !recovering) { output.write(temporal,p); return; }

        float3 current = input.sample(linearPixel,uv).rgb;
        float3 result;
        if (resolveEdge(input,depth,motion,uv,current,float3(temporal.rgb),result)) {
            output.write(half4(half3(result),temporal.a),p);
            return;
        }
        if (recovering) {
            // Consecutive moving rejections can carry stale foreground
            // into a blend. Preserve stationary and recovery-only weights.
            float gain = exposed ? 0.75f*(1.f-movingBlend(uv,float2(motion.read(q).xy))) : 0.5f;
            result = mix(current,float3(temporal.rgb),gain);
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
