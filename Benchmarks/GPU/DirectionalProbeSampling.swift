import Metal
import simd

// A fixed sampling budget for the bounded analytic probe fixtures. The CPU
// supplies proposal directions; Metal evaluates the view-dependent BRDF.
struct DirectionalProbeSampling {
    static let samplesPerProposal = 12
    static let maximumSamplesPerProposal = 48
    static func logicalSampleBytes(lobeCount: Int) -> Int {
        (3 + lobeCount) * (samplesPerProposal + maximumSamplesPerProposal)
            * MemoryLayout<SIMD4<Float>>.stride
    }

    struct LightUniform {
        let background: SIMD4<Float>
        let axis0: SIMD4<Float>
        let radiance0: SIMD4<Float>
        let axis1: SIMD4<Float>
        let radiance1: SIMD4<Float>
        let lobeCount: SIMD4<UInt32>
    }

    let uniform: LightUniform
    let directions: any MTLBuffer
    let logicalSampleBytes: Int

    init?(device: any MTLDevice, fixture: ProbeFixture, materials: [ProbeMaterial]) {
        let lobes = fixture.lobes
        let proposalCount = lobes.isEmpty ? 0 : lobes.count
        let blockSize = Self.samplesPerProposal + Self.maximumSamplesPerProposal
        let sampleCount = (materials.count + proposalCount) * blockSize
        let bytes = Self.logicalSampleBytes(lobeCount: proposalCount)
        guard materials.count == 3,
            materials.allSatisfy({
                (0...1).contains($0.metallic) && (0.05...1).contains($0.roughness)
            }), lobes.count <= 2, UInt64(bytes) <= device.maxBufferLength
        else { return nil }
        func packed(_ v: SIMD3<Double>) -> SIMD4<Float> {
            [Float(v.x), Float(v.y), Float(v.z), 0]
        }
        uniform = LightUniform(
            background: packed(fixture.radiance(lobeIntensities: Array(repeating: 0, count: lobes.count))),
            axis0: packed(lobes.first?.axis ?? [0, 1, 0]),
            radiance0: packed(lobes.first?.amplitude ?? .zero),
            axis1: packed(lobes.dropFirst().first?.axis ?? [0, 1, 0]),
            radiance1: packed(lobes.dropFirst().first?.amplitude ?? .zero),
            lobeCount: [UInt32(lobes.count), 0, 0, 0])
        var directions = [SIMD4<Float>]()
        directions.reserveCapacity(sampleCount)
        for material in materials {
            let alpha = material.roughness * material.roughness
            let a2 = alpha * alpha
            for count in [Self.samplesPerProposal, Self.maximumSamplesPerProposal] {
                for i in 0..<count {
                    let u = (Double(i) + 0.5) / Double(count)
                    let cosTheta = sqrt((1 - u) / (1 + (a2 - 1) * u))
                    let sinTheta = sqrt(max(0, 1 - cosTheta * cosTheta))
                    let azimuth = 2 * Double.pi * Self.radical2(i + 1)
                    directions.append(
                        packed([sinTheta * cos(azimuth), sinTheta * sin(azimuth), cosTheta]))
                }
            }
        }
        for lobe in lobes {
            let axis = lobe.axis
            let reference = abs(axis.y) < 0.99 ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(1, 0, 0)
            let tangent = simd_normalize(simd_cross(reference, axis))
            let bitangent = simd_cross(axis, tangent)
            for count in [Self.samplesPerProposal, Self.maximumSamplesPerProposal] {
                for i in 0..<count {
                    let u = (Double(i) + 0.5) / Double(count)
                    let cosTheta = pow(u, 1 / (probeExponent + 1))
                    let sinTheta = sqrt(max(0, 1 - cosTheta * cosTheta))
                    let azimuth = 2 * Double.pi * probeRadical3(i + 1)
                    let vector = axis * cosTheta + tangent * (sinTheta * cos(azimuth))
                        + bitangent * (sinTheta * sin(azimuth))
                    directions.append(packed(vector))
                }
            }
        }
        guard
            let buffer = device.makeBuffer(
                bytes: directions, length: bytes, options: .storageModeShared)
        else { return nil }
        self.directions = buffer
        self.logicalSampleBytes = bytes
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
        struct LobeLight {
            float4 background; float4 axis0; float4 radiance0; float4 axis1; float4 radiance1;
            uint4 lobeCount;
        };

        // Balance-heuristic MIS with equal samples from GGX and each normalized
        // cos^64 probe lobe. The denominator contains the complete proposal mixture.
        static float3 lobe_sample(float3 l, float3 h, float3 v, float3 f0,
                                  float3 axis0, float3 axis1, constant LobeLight &light,
                                  float a2, float gv) {
            float nl = l.z;
            float nh = saturate(h.z);
            float vh = saturate(dot(v, h));
            if (nl <= 0.0f || nh <= 0.0f || vh <= 0.0f) return float3(0.0f);
            float lobe0 = light.lobeCount.x > 0 ? saturate(dot(l, axis0)) : 0.0f;
            float lobe1 = light.lobeCount.x > 1 ? saturate(dot(l, axis1)) : 0.0f;
            for (uint i = 0; i < 6; ++i) { lobe0 *= lobe0; lobe1 *= lobe1; }
            float delta = (1.0f - nh) * (1.0f + nh) + a2 * nh * nh;
            // Cancel the shared GGX denominator algebraically.
            float weightedPDF = a2 * nh + 130.0f * vh * (lobe0 + lobe1) * delta * delta;
            float gl = nl + sqrt(a2 + (1.0f - a2) * nl * nl);
            float3 fresnel = f0 + (1.0f - f0) * pow(1.0f - vh, 5.0f);
            float3 radiance = light.radiance0.rgb * lobe0 + light.radiance1.rgb * lobe1;
            return fresnel * (4.0f * vh * a2 * nl / (gl * gv * weightedPDF)) * radiance;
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
            if (light.lobeCount.x > 0) {
                constexpr uint baseCount = \(samplesPerProposal);
                constexpr uint maximumCount = \(maximumSamplesPerProposal);
                constexpr uint blockSize = baseCount + maximumCount;
                float alpha = roughness * roughness;
                float a2 = alpha * alpha;
                float gv = nv + sqrt(a2 + (1.0f - a2) * nv * nv);
                float3 axis0 = split_local(light.axis0.xyz, u);
                float3 axis1 = split_local(light.axis1.xyz, u);
                float3 reflection = float3(0.0f - view.x, 0.0f - view.y, nv);
                float alignment = max(dot(reflection, axis0),
                                      light.lobeCount.x > 1 ? dot(reflection, axis1) : -1.0f);
                bool difficultPolishedView = roughness <= 0.1f && (alignment >= 0.92f || nv <= 0.2f);
                uint count = difficultPolishedView ? maximumCount : baseCount;
                uint sampleOffset = count == maximumCount ? baseCount : 0;
                float3 sum = 0.0f;
                for (uint i = 0; i < count; ++i) {
                    float3 halfVector = directions[panel * blockSize + sampleOffset + i].xyz;
                    float3 reflected = 2.0f * dot(view, halfVector) * halfVector - view;
                    sum += lobe_sample(reflected, halfVector, view, f0, axis0, axis1, light, a2, gv);
                    for (uint proposal = 0; proposal < light.lobeCount.x; ++proposal) {
                        float3 worldLight = directions[3 * blockSize + proposal * blockSize
                                                       + sampleOffset + i].xyz;
                        float3 localLight = split_local(worldLight, u);
                        if (localLight.z > 0.0f) {
                            sum += lobe_sample(localLight, normalize(localLight + view), view,
                                               f0, axis0, axis1, light, a2, gv);
                        }
                    }
                }
                specular += sum / float(count);
            }
            return float4(specular + split_diffuse(u.base.rgb, metallic, f0, nv, u.diffuse.rgb), 1.0f);
        }
        """
}
