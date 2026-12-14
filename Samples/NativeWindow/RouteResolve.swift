import AegisMetal
import Metal
import simd

/// Serial diagnostic on the lane's rigid projection. Keep ambient separate from
/// existing radiance and scale only the new, constant indirect term.
@MainActor
final class RouteResolve {
    let depth: any MTLTexture
    private let mask: any MTLTexture
    private let wrong: any MTLTexture
    private let lit: any MTLTexture
    private let output: any MTLTexture
    private let visibility: ScreenSpaceContactOcclusionPass
    private let ambient: any MTLComputePipelineState
    private let scaler: HDRSpatialUpscalePass?
    private let tone: ToneMapPass
    private let samples: any MTLBuffer
    private var previous: [Float16] = []
    private var shaded = 0
    private var varied = false
    private var scaled = 0
    private var fallback = 0

    init(device: any MTLDevice) throws {
        func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage, _ w: Int = 640, _ h: Int = 360) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            descriptor.usage = usage
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw RenderError.resources }
            return texture
        }
        let fx: HDRSpatialUpscalePass?
        do {
            fx = try HDRSpatialUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
                outputWidth: 960, outputHeight: 540, maximumOutputBytes: 960 * 540 * 8)
        } catch HDRSpatialUpscalePass.Failure.unsupported { fx = nil }
        scaler = fx
        visibility = try ScreenSpaceContactOcclusionPass(device: device)
        tone = try ToneMapPass(device: device)
        depth = try texture(.depth32Float, [.renderTarget, .shaderRead])
        mask = try texture(.rg16Float, [.renderTarget, .shaderRead])
        wrong = try texture(.rg16Float, [.renderTarget, .shaderRead], 320, 180)
        lit = try texture(.rgba16Float, [.shaderRead, .shaderWrite, fx?.requiredInputUsage ?? []])
        output = try texture(ToneMapPass.outputFormat, [.renderTarget, .shaderRead], 960, 540)
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void addAmbient(texture2d<half,access::read> color [[texture(0)]],
            texture2d<half,access::read> mask [[texture(1)]],
            texture2d<half,access::write> lit [[texture(2)]], uint2 p [[thread_position_in_grid]]) {
            half4 c = color.read(p);
            half2 m = mask.read(p).xy;
            if (m.y > 0) c.rgb += half3(0.06h * m.x);
            lit.write(c, p);
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        guard let fn = library.makeFunction(name: "addAmbient"),
              let samples = device.makeBuffer(length: 640 * 360 * 28 + 960 * 540 * 4, options: .storageModeShared)
        else { throw RenderError.resources }
        self.samples = samples
        ambient = try device.makeComputePipelineState(function: fn)
    }

    func encode(raw: any MTLTexture, resolved: any MTLTexture, baseline: any MTLTexture,
                command: any MTLCommandBuffer, deny: Bool) throws {
        let y = 1 / tan(Float.pi / 6)
        guard let config = ScreenSpaceContactOcclusionPass.Configuration(near: 0.08, far: 140,
            scale: [y * 9 / 16, y], radius: 1, maximumDistance: 48),
            !visibility.encode(depth: depth, output: wrong, configuration: config, command: command),
            visibility.encode(depth: depth, output: mask, configuration: config, command: command),
            let encoder = command.makeComputeCommandEncoder() else { throw RenderError.resources }
        encoder.setComputePipelineState(ambient)
        encoder.setTexture(resolved, index: 0)
        encoder.setTexture(mask, index: 1)
        encoder.setTexture(lit, index: 2)
        encoder.dispatchThreads(.init(width: 640, height: 360, depth: 1),
                                threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        let result: any MTLTexture
        if let scaler, !deny {
            guard let up = scaler.encode(source: lit, command: command),
                  tone.encode(source: up, output: output, command: command) else { throw RenderError.resources }
            result = output
            scaled += 1
        } else {
            guard scaler?.encode(source: wrong, command: command) == nil,
                  tone.encode(source: lit, output: baseline, command: command) else { throw RenderError.resources }
            result = baseline
            fallback += 1
        }
        guard let copy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
        var offset = 0
        for (src, bytes) in [(mask, 4), (raw, 8), (resolved, 8), (lit, 8), (result, 4)] {
            let row = src.width * bytes
            copy.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                      sourceSize: .init(width: src.width, height: src.height, depth: 1),
                      to: samples, destinationOffset: offset, destinationBytesPerRow: row, destinationBytesPerImage: row * src.height)
            offset += row * src.height
        }
        copy.endEncoding()
    }

    func check(reset: Bool, deny: Bool, vectors: UnsafePointer<SIMD4<Float>>,
               used: UnsafePointer<UInt16>, shift: Float) throws {
        let n = 640 * 360
        let p = samples.contents().assumingMemoryBound(to: Float16.self)
        let raw = p + 2 * n, resolved = raw + 4 * n, lit = resolved + 4 * n
        let priorShaded = shaded
        var open = 0
        for i in 0..<n {
            let m = Float(p[i * 2])
            guard (0...1).contains(m) else { throw RenderError.badCommand("Contact mask") }
            let delta: Float = p[2 * i + 1] > 0 ? m * 0.06 : 0
            if delta > 0 && m < 0.95 { shaded += 1 }
            if p[2 * i + 1] > 0 && m > 0.99 { open += 1 }
            let k = 4 * i
            var prior: Int?
            if used[i] != 0 {
                let v = vectors[i]
                let x = floor(Float(i % 640) + v.x + shift + 0.5)
                let y = floor(Float(i / 640) + v.y + 0.5)
                guard !reset, previous.count == 4 * n, x >= 0, x < 640, y >= 0, y < 360 else {
                    throw RenderError.badCommand("Unexpected history tap")
                }
                prior = (Int(y) * 640 + Int(x)) * 4
            }
            for c in k..<(k + 3) {
                var expected = Float(raw[c])
                if let prior { expected = (expected + Float(previous[prior + c - k])) / 2 }
                guard abs(Float(resolved[c]) - expected) <= 0.001,
                      abs(Float(lit[c]) - Float(resolved[c]) - delta) < 0.01 else {
                    throw RenderError.badCommand("Ambient or history mismatch")
                }
            }
        }
        if shaded > priorShaded && open > 0 { varied = true }
        previous = Array(UnsafeBufferPointer(start: raw, count: 4 * n))
        let rgb = samples.contents().advanced(by: n * 28).assumingMemoryBound(to: UInt32.self)
        let count = deny || scaler == nil ? n : 960 * 540
        for i in 1..<count where rgb[i] != rgb[0] { return }
        throw RenderError.badCommand("Uniform resolved output")
    }

    func verify() throws {
        print("Contact pixels", shaded, "MetalFX frames", scaled, "native fallback", fallback)
        guard varied, fallback > 0, scaler == nil || scaled > 0 else { throw RenderError.resources }
    }
}
