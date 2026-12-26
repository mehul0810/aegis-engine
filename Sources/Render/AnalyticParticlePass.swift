import AegisCore
import Metal
import simd

/// Analytic ballistic particles, with optional linearly moving source, for bounded visual cues.
/// At each 60 Hz simulation tick, the GPU evaluates particle position from its
/// ordinal and age. No dead/live buffer, CPU integration or history is needed.
public struct AnalyticParticleEmitter: Sendable {
    public let identifier: SceneRenderIdentifier
    public let birthTick: UInt32
    public let burstCount: Int?
    public let ratePerSecond: Int
    public let lifetimeTicks: UInt32
    /// Source position at the supplied frame tick. For a moving source,
    /// the caller supplies a fresh pose and a constant world-space velocity
    /// valid for the live interval; individual births stay at their birth position.
    public let origin: WorldPosition
    public let sourceVelocity: SIMD3<Float>
    public let velocity, velocityVariation, acceleration, linearColor: SIMD3<Float>
    public let sizePixels: SIMD2<Float>
    public let seed: UInt32
    public let visibilityMask: UInt64

    public init?(identifier: SceneRenderIdentifier, birthTick: UInt32, burstCount: Int? = nil,
                 ratePerSecond: Int, lifetimeTicks: UInt32, origin: WorldPosition,
                 velocity: SIMD3<Float>, velocityVariation: SIMD3<Float>, acceleration: SIMD3<Float>,
                 linearColor: SIMD3<Float>, sizePixels: SIMD2<Float>, seed: UInt32,
                 visibilityMask: UInt64 = .max, sourceVelocity: SIMD3<Float> = .zero) {
        guard (1...240).contains(ratePerSecond), (1...600).contains(lifetimeTicks),
              UInt64(ratePerSecond) * UInt64(lifetimeTicks) <= 60 * 1_024,
              burstCount.map({ (1...1_024).contains($0) }) ?? true,
              (0..<3).allSatisfy({ (-64...64).contains(sourceVelocity[$0]) && (-64...64).contains(velocity[$0]) &&
                  (0...64).contains(velocityVariation[$0]) &&
                  (-32...32).contains(acceleration[$0]) && (0...4).contains(linearColor[$0]) }),
              (1...24).contains(sizePixels.x), (1...24).contains(sizePixels.y) else { return nil }
        self.identifier = identifier; self.birthTick = birthTick; self.burstCount = burstCount
        self.ratePerSecond = ratePerSecond; self.lifetimeTicks = lifetimeTicks; self.origin = origin
        self.sourceVelocity = sourceVelocity; self.velocity = velocity; self.velocityVariation = velocityVariation; self.acceleration = acceleration
        self.linearColor = linearColor; self.sizePixels = sizePixels; self.seed = seed
        self.visibilityMask = visibilityMask
    }

    /// Particles are born at ordinal/rate seconds, including ordinal zero;
    /// death at exactly lifetime is exclusive. Arithmetic stays exact in UInt64.
    public func liveCount(at tick: UInt32) -> Int { span(at: tick)?.count ?? 0 }

    fileprivate func span(at tick: UInt32) -> (newest: UInt64, newestAge: Float, count: Int)? {
        guard tick >= birthTick else { return nil }
        let elapsed = UInt64(tick - birthTick)
        let rate = UInt64(ratePerSecond)
        let newest = min(elapsed * rate / 60, burstCount.map { UInt64($0 - 1) } ?? UInt64.max)
        let oldest: UInt64 = elapsed < UInt64(lifetimeTicks) ? 0 :
            (elapsed - UInt64(lifetimeTicks)) * rate / 60 + 1
        guard newest >= oldest else { return nil }
        return (newest, Float(elapsed * rate - newest * 60) / Float(60 * rate),
                Int(newest - oldest + 1))
    }
}

/// Immutable session/frame-owned list. On unload/remove, omit the emitter from
/// the next frame. Pause by keeping tick fixed; restart with a new generation.
public struct AnalyticParticleFrame: Sendable {
    public let generation: UInt64
    public let frameIdentifier: UInt64
    public let tick: UInt32
    public let emitters: [AnalyticParticleEmitter]
    public init?(generation: UInt64, frameIdentifier: UInt64, tick: UInt32,
                 emitters: [AnalyticParticleEmitter]) {
        guard generation > 0, emitters.count <= 32,
              Set(emitters.map(\.identifier)).count == emitters.count else { return nil }
        self.generation = generation; self.frameIdentifier = frameIdentifier; self.tick = tick
        self.emitters = emitters.sorted { $0.identifier.rawValue < $1.identifier.rawValue }
    }
}

/// Opt-in additive emissive particle pass on existing color/depth attachments.
/// The GPU computes every trajectory from a seeded ordinal; read-only depth
/// and order-independent additive blend preserve opaque geometry. This is not
/// a general translucent material compositor or a physical precipitation solver.
public final class AnalyticParticlePass {
    public struct Statistics: Equatable, Sendable {
        public let live, submitted, drawCalls: Int
        public var dropped: Int { live - submitted }
    }
    private struct Uniforms {
        var originAge, velocityRate, variationLife, acceleration, color, sizeViewport, sourceVelocity: SIMD4<Float>
        var seedOrdinal: SIMD4<UInt32>
        var viewProjection: simd_float4x4
    }

    private let pipeline: any MTLRenderPipelineState
    private let depthState: any MTLDepthStencilState
    private let colorFormat: MTLPixelFormat
    public init(device: any MTLDevice, colorFormat: MTLPixelFormat) throws {
        guard [.rgba16Float, .bgra8Unorm_srgb, .rgba8Unorm_srgb].contains(colorFormat),
              MemoryLayout<Uniforms>.stride == 192 else { throw RenderError.resources }
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "particleVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "particleFragment")
        descriptor.depthAttachmentPixelFormat = .depth32Float
        let color = descriptor.colorAttachments[0]!
        color.pixelFormat = colorFormat
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.destinationRGBBlendFactor = .one
        color.writeMask = [.red, .green, .blue]
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .less
        depth.isDepthWriteEnabled = false
        guard let state = device.makeDepthStencilState(descriptor: depth) else { throw RenderError.resources }
        depthState = state
        self.colorFormat = colorFormat
    }

    /// Call after normal opaque/transparent composition, before tone mapping,
    /// on the existing retaining command. Not for a scheduled graph between
    /// encodeScheduled and encodeResolve. A bounded population limit (0...8192)
    /// adapts visual density. A fair round-robin quota gives every visible
    /// emitter a cue when budget permits; newest live ordinals are retained.
    /// Stale session/frame, invalid input or attachment refusal writes nothing.
    public func encode(particles: AnalyticParticleFrame, generation: UInt64, frameIdentifier: UInt64,
                       view: SceneRenderView, alpha: Float, layerMask: UInt64 = .max,
                       maximumParticles: Int, color: any MTLTexture, depth: any MTLTexture,
                       command: any MTLCommandBuffer) -> Statistics? {
        guard command.device === color.device, command.retainedReferences,
              command.status == .notEnqueued else { return nil }
        return encodeImpl(particles: particles, generation: generation, frameIdentifier: frameIdentifier,
            view: view, alpha: alpha, layerMask: layerMask, maximumParticles: maximumParticles,
            color: color, depth: depth) { descriptor, draw in
            guard let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return false }
            draw(encoder)
            encoder.endEncoding()
            return true
        }
    }

    /// Frame-owned route for the generic snapshot renderer after an ordinary
    /// encode, without exposing its command or bypassing slot ownership.
    public func encode(particles: AnalyticParticleFrame, generation: UInt64, frameIdentifier: UInt64,
                       view: SceneRenderView, alpha: Float, layerMask: UInt64 = .max,
                       maximumParticles: Int, color: any MTLTexture, depth: any MTLTexture,
                       frame: SceneSnapshotFrame) -> Statistics? {
        guard frame.customEncodingDevice === color.device, frame.status == .notEnqueued else { return nil }
        return encodeImpl(particles: particles, generation: generation, frameIdentifier: frameIdentifier,
            view: view, alpha: alpha, layerMask: layerMask, maximumParticles: maximumParticles,
            color: color, depth: depth) { descriptor, draw in
            (try? frame.withRenderCommandEncoder(descriptor: descriptor) { encoder in
                draw(encoder)
                return true
            }) ?? false
        }
    }

    private func encodeImpl(particles: AnalyticParticleFrame, generation: UInt64, frameIdentifier: UInt64,
                            view: SceneRenderView, alpha: Float, layerMask: UInt64,
                            maximumParticles: Int, color: any MTLTexture, depth: any MTLTexture,
                            render: (MTLRenderPassDescriptor, (any MTLRenderCommandEncoder) -> Void) -> Bool)
        -> Statistics? {
        guard particles.generation == generation, particles.frameIdentifier == frameIdentifier,
              (0...8_192).contains(maximumParticles), color.device === pipeline.device,
              depth.device === color.device, color.pixelFormat == colorFormat, depth.pixelFormat == .depth32Float,
              color.textureType == .type2D, depth.textureType == .type2D,
              color.sampleCount == 1, depth.sampleCount == 1,
              color.width == depth.width, color.height == depth.height,
              (1...4096).contains(color.width), (1...4096).contains(color.height),
              color.usage.contains(.renderTarget), depth.usage.contains(.renderTarget),
              color.storageMode != .memoryless, depth.storageMode != .memoryless,
              color.hazardTrackingMode != .untracked, depth.hazardTrackingMode != .untracked,
              color.parent == nil, depth.parent == nil,
              color.buffer == nil, depth.buffer == nil,
              color.heap == nil, depth.heap == nil,
              color.iosurface == nil, depth.iosurface == nil,
              let camera = SceneSnapshotCameraMath.uniform(for: view, alpha: alpha) else { return nil }
        var visible: [(AnalyticParticleEmitter, SIMD3<Float>, UInt64, Float, Int)] = []
        var live = 0
        // Expand the frustum by maximum screen-space quad radius to avoid
        // dropping an overlapping edge. Motion sphere encloses the trajectory.
        var guardBand = matrix_identity_float4x4
        guardBand.columns.0.x = Float(color.width) / Float(color.width + 48)
        guardBand.columns.1.y = Float(color.height) / Float(color.height + 48)
        let frustum = SceneSnapshotCameraFrustum(viewProjection: guardBand * camera.viewProjection)
        for emitter in particles.emitters where emitter.visibilityMask & view.visibilityMask & layerMask != 0 {
            guard let span = emitter.span(at: particles.tick) else { continue }
            guard let origin = emitter.origin.relative(to: view.worldOrigin,
                maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                (0..<3).allSatisfy({ abs(origin[$0]) <= 65_536 }) else { return nil }
            let life = Float(emitter.lifetimeTicks) / 60
            let radius = simd_length(simd_abs(emitter.velocity - emitter.sourceVelocity) + emitter.velocityVariation) * life
                + 0.5 * simd_length(emitter.acceleration) * life * life
            if !frustum.intersectsSphere(center: origin, radiusMeters: Double(radius)) { continue }
            live += span.count
            visible.append((emitter, origin, span.newest, span.newestAge, span.count))
        }
        // At most 8,192 allocations of a single ordinal across up to 32 emitters.
        var quotas = [Int](repeating: 0, count: visible.count)
        var remaining = min(live, maximumParticles)
        while remaining > 0 {
            for i in quotas.indices where quotas[i] < visible[i].4 && remaining > 0 {
                quotas[i] += 1; remaining -= 1
            }
        }
        let submitted = quotas.reduce(0,+)
        guard submitted > 0 else { return Statistics(live: live, submitted: 0, drawCalls: 0) }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .load
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .load
        pass.depthAttachment.storeAction = .store
        var draws = 0
        guard render(pass, { encoder in
            encoder.label = "AEGIS bounded analytic particles"
            encoder.setRenderPipelineState(pipeline)
            encoder.setDepthStencilState(depthState)
            for i in quotas.indices where quotas[i] > 0 {
                let (e, origin, ordinal, age, _) = visible[i]
                var u = Uniforms(originAge: SIMD4(origin, age),
                    velocityRate: SIMD4(e.velocity, Float(e.ratePerSecond)),
                    variationLife: SIMD4(e.velocityVariation, Float(e.lifetimeTicks)/60),
                    acceleration: SIMD4(e.acceleration, 0), color: SIMD4(e.linearColor, 0),
                    sizeViewport: [e.sizePixels.x,e.sizePixels.y,Float(color.width),Float(color.height)],
                    sourceVelocity: SIMD4(e.sourceVelocity, 0),
                    seedOrdinal: [e.seed,UInt32(truncatingIfNeeded: ordinal),UInt32(truncatingIfNeeded: ordinal >> 32),0],
                    viewProjection: camera.viewProjection)
                encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: quotas[i])
                draws += 1
            }
        }) else { return nil }
        return Statistics(live: live, submitted: submitted, drawCalls: draws)
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Uniforms {
        float4 originAge, velocityRate, variationLife, acceleration, color, sizeViewport, sourceVelocity;
        uint4 seedOrdinal;
        float4x4 viewProjection;
    };
    struct ParticleVertex {
        float4 position [[position]];
        float2 uv;
        float3 color;
    };
    uint particleHash(uint n) {
        n ^= n >> 16; n *= 0x7feb352du;
        n ^= n >> 15; n *= 0x846ca68bu; return n ^ (n >> 16);
    }
    float variation(uint n) { return float(particleHash(n) >> 8) / 8388608.f - 1.f; }
    vertex ParticleVertex particleVertex(uint vertexID [[vertex_id]], uint id [[instance_id]],
                                         constant Uniforms &u [[buffer(0)]]) {
        const float2 corners[6] = {{-1,-1},{1,-1},{1,1},{-1,-1},{1,1},{-1,1}};
        float age = u.originAge.w + float(id) / u.velocityRate.w;
        uint lo = u.seedOrdinal.y - id;
        uint hi = u.seedOrdinal.z - uint(id > u.seedOrdinal.y);
        uint hash = particleHash(u.seedOrdinal.x ^ lo ^ particleHash(hi));
        float3 v = u.velocityRate.xyz + u.variationLife.xyz *
            float3(variation(hash),variation(hash+1u),variation(hash+2u));
        float3 p = u.originAge.xyz + age*(v-u.sourceVelocity.xyz) + .5f*age*age*u.acceleration.xyz;
        float4 clip = u.viewProjection * float4(p,1);
        float2 corner = corners[vertexID];
        // Full diameter is sizePixels; clip-space radius is size/viewport.
        clip.xy += corner * u.sizeViewport.xy / u.sizeViewport.zw * clip.w;
        float fade = clamp(1.f - age/u.variationLife.w,0.f,1.f);
        if (clip.w <= 0.f) clip = float4(2,2,2,1);
        return {clip,corner,u.color.xyz*fade};
    }
    fragment float4 particleFragment(ParticleVertex in [[stage_in]]) {
        float alpha = max(0.f,1.f-dot(in.uv,in.uv));
        return float4(in.color*alpha,0);
    }
    """
}
