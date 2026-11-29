import Metal
import simd

// A fixed sampling budget for the original single-lobe HDR fixtures. The CPU
// supplies only quadrature directions. Metal evaluates the view-dependent BRDF.
struct DirectionalProbeSampling {
    static let samplesPerProposal = 48
    static let logicalSampleBytes = 4 * samplesPerProposal * MemoryLayout<SIMD4<Float>>.stride

    struct LightUniform {
        let axis: SIMD4<Float>
        let background: SIMD4<Float>
        let lobe: SIMD4<Float>
    }

    let fixture: ProbeFixture
    let uniform: LightUniform
    let directions: any MTLBuffer

    init?(device: any MTLDevice, fixture: ProbeFixture, materials: [ProbeMaterial]) {
        guard materials.count == 3,
            materials.allSatisfy({
                (0...1).contains($0.metallic) && (0.05...1).contains($0.roughness)
            }), UInt64(Self.logicalSampleBytes) <= device.maxBufferLength
        else { return nil }
        let axis = fixture.directionalAxis
        let tangent = simd_normalize(simd_cross(SIMD3<Double>(0, 1, 0), axis))
        let bitangent = simd_cross(axis, tangent)
        let background = fixture.radiance(lobeIntensity: 0)
        let lobe = fixture.radiance(lobeIntensity: 1) - background
        func packed(_ v: SIMD3<Double>) -> SIMD4<Float> {
            [Float(v.x), Float(v.y), Float(v.z), 0]
        }
        uniform = LightUniform(
            axis: packed(axis), background: packed(background), lobe: packed(lobe))
        self.fixture = fixture
        var directions = [SIMD4<Float>]()
        directions.reserveCapacity(4 * Self.samplesPerProposal)
        for material in materials {
            let alpha = material.roughness * material.roughness
            let a2 = alpha * alpha
            for i in 0..<Self.samplesPerProposal {
                let u = (Double(i) + 0.5) / Double(Self.samplesPerProposal)
                let cosTheta = sqrt((1 - u) / (1 + (a2 - 1) * u))
                let sinTheta = sqrt(max(0, 1 - cosTheta * cosTheta))
                let azimuth = 2 * Double.pi * Self.radical2(i + 1)
                directions.append(
                    packed([sinTheta * cos(azimuth), sinTheta * sin(azimuth), cosTheta]))
            }
        }
        for i in 0..<Self.samplesPerProposal {
            let u = (Double(i) + 0.5) / Double(Self.samplesPerProposal)
            let cosTheta = pow(u, 1 / 65.0)
            let sinTheta = sqrt(max(0, 1 - cosTheta * cosTheta))
            let azimuth = 2 * Double.pi * probeRadical3(i + 1)
            let vector =
                axis * cosTheta + tangent * (sinTheta * cos(azimuth)) + bitangent
                * (sinTheta * sin(azimuth))
            directions.append(packed(vector))
        }
        guard
            let buffer = device.makeBuffer(
                bytes: directions, length: Self.logicalSampleBytes, options: .storageModeShared)
        else { return nil }
        self.directions = buffer
    }

    private static func radical2(_ index: Int) -> Double {
        var remaining = index
        var weight = 0.5
        var value = 0.0
        while remaining > 0 {
            if remaining.isMultiple(of: 2) == false { value += weight }
            remaining >>= 1
            weight *= 0.5
        }
        return value
    }

    static let shader = """
        struct LobeLight { float4 axis; float4 background; float4 lobe; };

        // Balance-heuristic MIS with equal samples from D(H)*NoH and the
        // normalized cos^64 lobe. The weight is f(L) / (pGGX(L) + pLight(L)).
        static float3 lobe_sample(float3 l, float3 h, float3 v, float3 f0, float3 axis,
                                  float a2, float gv) {
            float nl = l.z;
            float nh = saturate(h.z);
            float vh = saturate(dot(v, h));
            if (nl <= 0.0f || nh <= 0.0f || vh <= 0.0f) return float3(0.0f);
            float lobe = saturate(dot(l, axis));
            for (uint i = 0; i < 6; ++i) lobe *= lobe;
            float delta = (1.0f - nh) * (1.0f + nh) + a2 * nh * nh;
            // Cancel the shared GGX denominator algebraically.
            float weightedPDF = a2 * nh + 130.0f * vh * lobe * delta * delta;
            float gl = nl + sqrt(a2 + (1.0f - a2) * nl * nl);
            float3 fresnel = f0 + (1.0f - f0) * pow(1.0f - vh, 5.0f);
            return fresnel * (4.0f * vh * a2 * lobe * nl / (gl * gv * weightedPDF));
        }

        fragment float4 directional_sampling(SplitOut in [[stage_in]], constant SplitUniform &u [[buffer(0)]],
                                              constant LobeLight &light [[buffer(1)]],
                                              const device float4 *directions [[buffer(2)]],
                                              texture2d<float> lut [[texture(1)]]) {
            constexpr sampler samplerLUT(coord::normalized, address::clamp_to_edge, filter::linear);
            uint panel = split_panel(in.uv.x);
            float2 factors = split_factors(panel, u);
            float metallic = factors.x;
            float roughness = factors.y;
            float3 view = u.view.xyz;
            float nv = view.z;
            float3 f0 = mix(float3(0.04f), u.base.rgb, metallic);
            float2 position = saturate((float2(nv, roughness) - 0.05f) / 0.95f);
            float2 ab = lut.sample(samplerLUT, (position * 63.0f + 0.5f) / 64.0f, level(0.0f)).rg;
            float3 specular = light.background.rgb * (f0 * ab.x + ab.y);
            if (any(light.lobe.rgb > 0.0f)) {
                constexpr uint count = \(samplesPerProposal);
                float alpha = roughness * roughness;
                float a2 = alpha * alpha;
                float gv = nv + sqrt(a2 + (1.0f - a2) * nv * nv);
                float3 sum = 0.0f;
                for (uint i = 0; i < count; ++i) {
                    float3 halfVector = directions[panel * count + i].xyz;
                    float3 reflected = 2.0f * dot(view, halfVector) * halfVector - view;
                    sum += lobe_sample(reflected, halfVector, view, f0, light.axis.xyz, a2, gv);
                    float3 fromLight = directions[3 * count + i].xyz;
                    if (fromLight.z > 0.0f) {
                        sum += lobe_sample(fromLight, normalize(fromLight + view), view,
                                           f0, light.axis.xyz, a2, gv);
                    }
                }
                specular += light.lobe.rgb * sum / float(count);
            }
            return float4(specular + split_diffuse(u.base.rgb, metallic, f0, nv, u.diffuse.rgb), 1.0f);
        }
        """
}
