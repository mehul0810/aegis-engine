import Metal
import simd

/// The benchmark retains one raw frame using a copy or rotating render targets.
package final class MixedTemporalResolve {
    package enum HistoryPolicy { case copy, rotate }

    package static let bytesPerPixel = 18
    package let output: any MTLTexture
    package let contribution: any MTLTexture
    package let spareRaw: any MTLTexture
    private let policy: HistoryPolicy
    private var useSpare = false
    private var hasRawHistory = false
    private let pipeline: any MTLComputePipelineState

    package init(device: any MTLDevice, width: Int, height: Int, policy: HistoryPolicy) throws {
        guard (1...3840).contains(width), (1...2160).contains(height) else { throw RenderError.resources }
        func texture(_ format: MTLPixelFormat, usage: MTLTextureUsage) throws -> any MTLTexture {
            let info = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                 height: height, mipmapped: false)
            info.storageMode = .private
            info.hazardTrackingMode = .tracked
            info.usage = usage
            guard let texture = device.makeTexture(descriptor: info) else { throw RenderError.resources }
            return texture
        }
        output = try texture(.rgba16Float, usage: [.shaderWrite, .shaderRead])
        contribution = try texture(.r16Uint, usage: .shaderWrite)
        self.policy = policy
        spareRaw = try texture(.rgba16Float, usage: policy == .rotate ? [.shaderRead, .renderTarget] : .shaderRead)
        let shader = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void mixed_resolve(texture2d<half, access::read> current [[texture(0)]],
                texture2d<float, access::read> motion [[texture(1)]], texture2d<half, access::read> prior [[texture(2)]],
                texture2d<half, access::write> output [[texture(3)]], texture2d<uint, access::write> used [[texture(4)]],
                constant float4 *u [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            const float2 size = u[0].xy, shift = u[0].zw;
            if (any(id >= uint2(size))) return;
            const half4 now = current.read(id);
            half4 result = now;
            uint contributed = 0u;
            if (u[1].x != 0.0f) {
                const float4 v = motion.read(id);
                if (v.z == 1.0f && v.w == 1.0f && all(isfinite(v)) && all(isfinite(float4(now)))) {
                    const float2 position = float2(id) + v.xy;
                    const float2 target = position + shift;
                    const float2 q = floor(target + 0.5f);
                    const float2 delta = q - target;
                    if (all(q == floor(position + 0.5f)) && all(q >= 0.0f) && all(q < size) &&
                        all(abs(delta) < 0.5f) && any((delta >= 0.0f) != (-shift >= 0.0f))) {
                        const half4 old = prior.read(uint2(q));
                        if (all(isfinite(float4(old)))) {
                            result = half4(half3((float3(now.rgb) + float3(old.rgb)) * 0.5f), now.a);
                            contributed = 1u;
                        }
                    }
                }
            }
            output.write(result, id);
            used.write(uint4(contributed, 0u, 0u, 0u), id);
        }
        """
        let library = try device.makeLibrary(source: shader, options: nil)
        guard let function = library.makeFunction(name: "mixed_resolve") else { throw RenderError.resources }
        pipeline = try device.makeComputePipelineState(function: function)
    }

    package func currentRaw(primary: any MTLTexture) -> any MTLTexture { useSpare ? spareRaw : primary }

    package func completed(producedHistory: Bool) {
        hasRawHistory = producedHistory
        if producedHistory && policy == .rotate { useSpare.toggle() }
    }

    package func encode(primary: any MTLTexture, motion: any MTLTexture, shift: SIMD2<Float>,
                useHistory: Bool, command: any MTLCommandBuffer) throws {
        let current = currentRaw(primary: primary)
        let history = useSpare ? primary : spareRaw
        try encodeColor(current: current, history: history, motion: motion, shift: shift,
                        useHistory: useHistory && hasRawHistory, command: command)
        guard policy == .copy else { return }
        guard let copy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        copy.copy(from: current, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: .init(width: current.width, height: current.height, depth: 1),
                  to: history, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin)
        copy.endEncoding()
    }

    package func encodeColor(current: any MTLTexture, history: any MTLTexture, motion: any MTLTexture,
                     shift: SIMD2<Float>, useHistory: Bool, command: any MTLCommandBuffer) throws {
        guard let compute = command.makeComputeCommandEncoder() else { throw RenderError.resources }
        compute.label = "Mixed HDR temporal reference"
        compute.setComputePipelineState(pipeline)
        compute.setTexture(current, index: 0)
        compute.setTexture(motion, index: 1)
        compute.setTexture(history, index: 2)
        compute.setTexture(output, index: 3)
        compute.setTexture(contribution, index: 4)
        var options = (SIMD4(Float(output.width), Float(output.height), shift.x, shift.y),
                       SIMD4<Float>(useHistory ? 1 : 0, 0, 0, 0))
        compute.setBytes(&options, length: MemoryLayout.size(ofValue: options), index: 0)
        let size = MTLSize(width: output.width, height: output.height, depth: 1)
        compute.dispatchThreads(size, threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
        compute.endEncoding()
    }
}
