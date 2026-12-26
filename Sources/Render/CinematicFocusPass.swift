import Metal
import simd

/// Stateless, opt-in depth-gated lens blur for current scene-linear HDR.
/// Call before display/UI resolve, with current-frame linear view depth.
/// No history sampling, hidden texture allocation, or default route change.
public final class CinematicFocusPass {
    private let pipeline: any MTLComputePipelineState
    public static let maximumDimension = 4_096
    public static let maximumPixels = 8_847_360

    public init(device: any MTLDevice) throws {
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        guard let function = library.makeFunction(name: "aegis_cinematic_focus") else { throw RenderError.resources }
        pipeline = try device.makeComputePipelineState(function: function)
    }

    /// Budget includes actual output allocation and worst-case color/depth
    /// reads. Caller owns all inputs and output, including frame lifetime.
    /// Invalid/absent depth stays sharp. Output is never aliased with source.
    @discardableResult
    public func encode(source: any MTLTexture, linearDepth: any MTLTexture, output: any MTLTexture,
                       optics: CinematicCameraOptics, maximumOutputBytes: Int,
                       maximumSampleCount: Int, command: any MTLCommandBuffer) -> Bool {
        guard let focus = optics.focus, command.status == .notEnqueued, command.retainedReferences,
              pipeline.device === command.device,
              source.pixelFormat == .rgba16Float, output.pixelFormat == .rgba16Float,
              linearDepth.pixelFormat == .r32Float,
              source.usage.contains(.shaderRead), linearDepth.usage.contains(.shaderRead),
              output.usage.contains(.shaderWrite),
              source.width <= Self.maximumDimension, source.height <= Self.maximumDimension,
              source.width > 0, source.height > 0, source.width <= Self.maximumPixels / source.height,
              maximumOutputBytes >= output.allocatedSize,
              maximumSampleCount >= source.width * source.height * (1 + 8 * focus.rings)
        else { return false }
        let textures = [source, linearDepth, output]
        guard Set(textures.map { ObjectIdentifier($0) }).count == textures.count,
              textures.allSatisfy({ t in
                  t.device === command.device && t.textureType == .type2D && t.sampleCount == 1 &&
                  t.width == source.width && t.height == source.height &&
                  t.storageMode != .memoryless && t.hazardTrackingMode != .untracked &&
                  t.parent == nil && t.buffer == nil && t.heap == nil && t.iosurface == nil
              }), let encoder = command.makeComputeCommandEncoder() else { return false }
        var lens = SIMD4<Float>(focus.focalLengthMM, focus.fNumber, focus.sensorWidthMM,
                                focus.focusDistanceMetres * 1_000)
        var bounds = SIMD4<Float>(Float(focus.maximumRadiusPixels), Float(focus.rings),
                                  optics.absoluteDepthToleranceMetres, optics.relativeDepthTolerance)
        encoder.label = "AEGIS cinematic focus"
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(linearDepth, index: 1)
        encoder.setTexture(output, index: 2)
        encoder.setBytes(&lens, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setBytes(&bounds, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
        let width = min(pipeline.threadExecutionWidth, source.width)
        let height = min(max(1, pipeline.maxTotalThreadsPerThreadgroup / width), source.height)
        encoder.dispatchThreads(MTLSize(width: source.width, height: source.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
        encoder.endEncoding()
        return true
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void aegis_cinematic_focus(texture2d<float, access::read> color [[texture(0)]],
                                      texture2d<float, access::read> depth [[texture(1)]],
                                      texture2d<float, access::write> output [[texture(2)]],
                                      constant float4 &lens [[buffer(0)]],
                                      constant float4 &bounds [[buffer(1)]],
                                      uint2 pixel [[thread_position_in_grid]]) {
        uint2 size = uint2(color.get_width(), color.get_height());
        if (any(pixel >= size)) return;
        float4 center = color.read(pixel);
        float d = depth.read(pixel).r;
        if (!(isfinite(d) && d > 0.f) || !all(isfinite(center))) {
            output.write(center, pixel); return;
        }
        float mm = d * 1000.f;
        if (!isfinite(mm)) { output.write(center, pixel); return; }
        float radius = min(bounds.x, lens.x*lens.x/(lens.y*(lens.w-lens.x)) *
            abs((mm-lens.w)/mm) * float(size.x)/(2.f*lens.z));
        if (!isfinite(radius) || radius < .5f) { output.write(center, pixel); return; }
        const float2 directions[8] = {
           {1,0},{-1,0},{0,1},{0,-1},{.70710678f,.70710678f},{-.70710678f,.70710678f},
           {.70710678f,-.70710678f},{-.70710678f,-.70710678f}
        };
        float3 sum = center.rgb; uint count = 1;
        for (uint ring = 1; ring <= uint(bounds.y); ++ring) {
            for (uint i = 0; i < 8; ++i) {
                float2 offset = directions[i] * radius * float(ring) / bounds.y;
                int2 delta = int2(copysign(floor(abs(offset)+.5f), offset));
                int2 tap = int2(pixel) + delta;
                if (all(delta == int2(0)) || any(tap < int2(0)) || any(tap >= int2(size))) continue;
                float other = depth.read(uint2(tap)).r;
                if (!(isfinite(other) && other > 0.f) ||
                    abs(d-other) > bounds.z + min(d,other)*bounds.w) continue;
                float3 sample = color.read(uint2(tap)).rgb;
                if (!all(isfinite(sample))) continue;
                sum += sample; count++;
            }
        }
        output.write(float4(min(sum/float(count), float3(65504.f)), center.a), pixel);
    }
    """
}
