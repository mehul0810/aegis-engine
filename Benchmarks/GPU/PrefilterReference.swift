import AegisCore
import Foundation
import Metal
import simd

enum PrefilterError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self {
        case .failed(let message): "IBL prefilter: \(message)"
        }
    }
}
private let filteredWidth = 64
private let filteredHeight = 32
private let roughnessLevels: [Double] = [0.05, 0.15, 0.30, 0.45, 0.60, 0.75, 0.90, 1.0]
let filteredBytes = filteredWidth * filteredHeight * roughnessLevels.count * 8
private let lookupSize = 64
let lookupBytes = lookupSize * lookupSize * 4
private let integrationSamples = 1024
private let profileSize = 1025

private struct PrefilterSample {
    let x: Double, y: Double, z: Double
}
private func sampleHalfVectors(roughness: Double, count: Int) -> [PrefilterSample] {
    let alpha = roughness * roughness
    let a2 = alpha * alpha
    return (0..<count).map { i in
        let u = (Double(i) + 0.5) / Double(count)
        let phi = 2 * Double.pi * probeRadical3(i + 1)
        let z = sqrt((1 - u) / (1 + (a2 - 1) * u))
        let radial = sqrt(max(0, 1 - z * z))
        return PrefilterSample(x: radial * cos(phi), y: radial * sin(phi), z: z)
    }
}
private func pow64(_ v: Double) -> Double {
    let x = max(0, v)
    let x2 = x * x
    let x4 = x2 * x2
    let x8 = x4 * x4
    let x16 = x8 * x8
    let x32 = x16 * x16
    return x32 * x32
}
// The two directional fixtures are rotations of the same analytic lobe.
// Convolve its polar profile once per roughness and reuse it when rasterizing
// each fixed equirectangular atlas. This is a fixture-only precomputation, not
// an asset prefilter or a general probe baker.
func makeProfiles() -> [[Double]] {
    roughnessLevels.map { roughness in
        let samples = sampleHalfVectors(roughness: roughness, count: integrationSamples)
        let rays = samples.compactMap { h -> (Double, Double, Double)? in
            let nl = 2 * h.z * h.z - 1
            return nl > 0 ? (2 * h.z * h.x, nl, nl) : nil
        }
        let weight = max(1e-12, rays.reduce(0) { $0 + $1.2 })
        return (0..<profileSize).map { i in
            let cosine = Double(i) * 2 / Double(profileSize - 1) - 1
            let sine = sqrt(max(0, 1 - cosine * cosine))
            var value = 0.0
            for ray in rays { value += pow64(ray.0 * sine + ray.1 * cosine) * ray.2 }
            return value / weight
        }
    }
}
func makeFilteredProbe(device: any MTLDevice, fixture: ProbeFixture, profiles: [[Double]])
    throws -> any MTLTexture
{
    guard profiles.count == roughnessLevels.count, profiles.allSatisfy({ $0.count == profileSize })
    else { throw PrefilterError.failed("profile size") }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba16Float, width: filteredWidth,
        height: filteredHeight * roughnessLevels.count, mipmapped: false)
    descriptor.storageMode = .shared
    descriptor.usage = .shaderRead
    guard let texture = device.makeTexture(descriptor: descriptor) else {
        throw PrefilterError.failed("filtered texture")
    }
    var texels = [UInt16]()
    texels.reserveCapacity(filteredWidth * filteredHeight * roughnessLevels.count * 4)
    for level in 0..<roughnessLevels.count {
        for y in 0..<filteredHeight {
            for x in 0..<filteredWidth {
                let theta = Double.pi * (Double(y) + 0.5) / Double(filteredHeight)
                let phi = 2 * Double.pi * ((Double(x) + 0.5) / Double(filteredWidth) - 0.5)
                let direction = SIMD3<Double>(
                    sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi))
                let intensities = fixture.lobes.map { lobe -> Double in
                    let value = max(
                        0,
                        min(
                            Double(profileSize - 1),
                            (simd_dot(direction, lobe.axis) + 1) * 0.5
                                * Double(profileSize - 1)))
                    let lo = Int(floor(value))
                    let hi = min(profileSize - 1, lo + 1)
                    let fraction = value - Double(lo)
                    return profiles[level][lo] * (1 - fraction) + profiles[level][hi] * fraction
                }
                let color = fixture.radiance(lobeIntensities: intensities)
                for channel in [color.x, color.y, color.z, 1] {
                    texels.append(Float16(channel).bitPattern)
                }
            }
        }
    }
    texels.withUnsafeBytes { raw in
        if let ptr = raw.baseAddress {
            texture.replace(
                region: MTLRegionMake2D(
                    0, 0, filteredWidth, filteredHeight * roughnessLevels.count),
                mipmapLevel: 0,
                withBytes: ptr, bytesPerRow: filteredWidth * 8)
        }
    }
    return texture
}

// Integrate the existing correlated-GGX visibility and Schlick-Fresnel terms
// for white radiance, tabulated over N dot V and perceptual roughness.
private func integrateBRDF(nv: Double, roughness: Double, samples: [PrefilterSample]) -> SIMD2<
    Double
> {
    let alpha = roughness * roughness
    let a2 = alpha * alpha
    let viewX = sqrt(max(0, 1 - nv * nv))
    var a = 0.0
    var b = 0.0
    for h in samples {
        let vh = viewX * h.x + nv * h.z
        guard vh > 0, h.z > 0 else { continue }
        let nl = 2 * vh * h.z - nv
        guard nl > 0 else { continue }
        let gl = nl + sqrt(a2 + (1 - a2) * nl * nl)
        let gv = nv + sqrt(a2 + (1 - a2) * nv * nv)
        let weight = 4 * nl * vh / (gl * gv * h.z)
        let f = pow(1 - vh, 5)
        a += (1 - f) * weight
        b += f * weight
    }
    return SIMD2(a, b) / Double(samples.count)
}
func makeBRDFLookup(device: any MTLDevice) throws -> any MTLTexture {
    let desc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rg16Float, width: lookupSize, height: lookupSize, mipmapped: false)
    desc.storageMode = .shared
    desc.usage = .shaderRead
    guard let texture = device.makeTexture(descriptor: desc) else {
        throw PrefilterError.failed("BRDF lookup")
    }
    var texels = [UInt16]()
    texels.reserveCapacity(lookupSize * lookupSize * 2)
    for y in 0..<lookupSize {
        let roughness = 0.05 + 0.95 * Double(y) / Double(lookupSize - 1)
        let samples = sampleHalfVectors(roughness: roughness, count: integrationSamples)
        for x in 0..<lookupSize {
            let nv = 0.05 + 0.95 * Double(x) / Double(lookupSize - 1)
            let value = integrateBRDF(nv: nv, roughness: roughness, samples: samples)
            texels.append(Float16(value.x).bitPattern)
            texels.append(Float16(value.y).bitPattern)
        }
    }
    texels.withUnsafeBytes { raw in
        if let ptr = raw.baseAddress {
            texture.replace(
                region: MTLRegionMake2D(0, 0, lookupSize, lookupSize), mipmapLevel: 0,
                withBytes: ptr, bytesPerRow: lookupSize * 4)
        }
    }
    return texture
}

struct ProbeSurfaceBasis {
    let tangent: SIMD3<Double>
    let bitangent: SIMD3<Double>
    let normal: SIMD3<Double>

    init(normal source: SIMD3<Double>) {
        normal = simd_normalize(source)
        let reference = abs(normal.y) < 0.99 ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(1, 0, 0)
        tangent = simd_normalize(simd_cross(reference, normal))
        bitangent = simd_cross(normal, tangent)
    }

    func worldDirection(_ local: SIMD3<Double>) -> SIMD3<Double> {
        tangent * local.x + bitangent * local.y + normal * local.z
    }

    func localDirection(_ world: SIMD3<Double>) -> SIMD3<Double> {
        [simd_dot(world, tangent), simd_dot(world, bitangent), simd_dot(world, normal)]
    }
}

struct HeldView {
    let name: String, nv: Double, sign: Double
    let azimuth: Double
    let basis: ProbeSurfaceBasis

    init(name: String, nv: Double, sign: Double, azimuth: Double = 0,
         normal: SIMD3<Double> = [0, 0, 1]) {
        self.name = name
        self.nv = nv
        self.sign = sign
        self.azimuth = azimuth
        self.basis = ProbeSurfaceBasis(normal: normal)
    }

    var normal: SIMD3<Double> { basis.normal }
    var vector: SIMD3<Double> {
        let tangent = sign * sqrt(max(0, 1 - nv * nv))
        return [tangent * cos(azimuth), tangent * sin(azimuth), nv]
    }

    var worldVector: SIMD3<Double> { basis.worldDirection(vector) }
}
// The two 60-degree views face opposite azimuths; 0.2 is about 78.5 degrees.
let heldViews = [
    HeldView(name: "normal", nv: 1, sign: 1), HeldView(name: "oblique-left", nv: 0.5, sign: -1),
    HeldView(name: "oblique-right", nv: 0.5, sign: 1), HeldView(name: "grazing", nv: 0.2, sign: -1),
]
private func radical5(_ n: Int) -> Double {
    var i = n
    var scale = 0.2
    var result = 0.0
    while i > 0 {
        result += Double(i % 5) * scale
        i /= 5
        scale /= 5
    }
    return result
}

func orientedProbeDiffuseIrradiance(
    _ fixture: ProbeFixture, view: HeldView, count: Int
) -> SIMD3<Double> {
    var sum = SIMD3<Double>.zero
    for i in 0..<count {
        let u = (Double(i) + 0.5) / Double(count)
        let phi = 2 * Double.pi * probeRadical3(i + 1)
        let radius = sqrt(u)
        let local = SIMD3<Double>(radius * cos(phi), radius * sin(phi), sqrt(1 - u))
        sum += fixture.radiance(view.basis.worldDirection(local))
    }
    return sum / Double(count)
}

func viewOracle(
    _ fixture: ProbeFixture, _ material: ProbeMaterial, _ view: HeldView, count: Int
) -> SIMD3<Double> {
    let v = view.vector
    let nv = view.nv
    let roughness = material.roughness
    let metallic = material.metallic
    let alpha = roughness * roughness
    let a2 = alpha * alpha
    let f0 = SIMD3<Double>(repeating: 0.04) * (1 - metallic) + probeBase * metallic
    var specular = SIMD3<Double>.zero
    for i in 0..<count {
        let u = (Double(i) + 0.5) / Double(count)
        let phi = 2 * Double.pi * radical5(i + 1)
        let nh = sqrt((1 - u) / (1 + (a2 - 1) * u))
        let radius = sqrt(max(0, 1 - nh * nh))
        let h = SIMD3<Double>(radius * cos(phi), radius * sin(phi), nh)
        let vh = simd_dot(v, h)
        if vh <= 0 || nh <= 0 { continue }
        let l = 2 * vh * h - v
        let nl = l.z
        if nl <= 0 { continue }
        let gl = nl + sqrt(a2 + (1 - a2) * nl * nl)
        let gv = nv + sqrt(a2 + (1 - a2) * nv * nv)
        let f = f0 + (SIMD3<Double>(repeating: 1) - f0) * pow(1 - vh, 5)
        specular += fixture.radiance(view.basis.worldDirection(l)) * f
            * (4 * nl * vh / (gl * gv * nh))
    }
    let fview = f0 + (SIMD3<Double>(repeating: 1) - f0) * pow(1 - nv, 5)
    let diffuse =
        orientedProbeDiffuseIrradiance(fixture, view: view, count: 8192)
        * (SIMD3<Double>(repeating: 1) - fview)
        * probeBase
        * (1 - metallic)
    return specular / Double(count) + diffuse
}

// Independent product quadrature in outgoing-light coordinates. This integrates the
// Cook-Torrance BRDF over uniform polar-angle and azimuth samples rather than sampling GGX half vectors.
func hemisphereQuadratureOracle(
    _ fixture: ProbeFixture, _ material: ProbeMaterial, _ view: HeldView,
    polarCount: Int, azimuthCount: Int
) -> SIMD3<Double> {
    let nv = view.nv
    let v = view.vector
    let alpha = material.roughness * material.roughness
    let alphaSquared = alpha * alpha
    let f0 = SIMD3<Double>(repeating: 0.04) * (1 - material.metallic) + probeBase * material.metallic
    let azimuths = (0..<azimuthCount).map { index -> SIMD2<Double> in
        let phi = 2 * Double.pi * (Double(index) + 0.5) / Double(azimuthCount)
        return SIMD2(cos(phi), sin(phi))
    }
    let polarStep = Double.pi / (2 * Double(polarCount))
    let azimuthStep = 2 * Double.pi / Double(azimuthCount)
    var specular = SIMD3<Double>.zero
    var diffuseIrradianceOverPi = SIMD3<Double>.zero

    for polarIndex in 0..<polarCount {
        let theta = (Double(polarIndex) + 0.5) * polarStep
        let nl = cos(theta)
        let tangent = sin(theta)
        let solidAngleStep = tangent * polarStep * azimuthStep
        let gl = nl + sqrt(alphaSquared + (1 - alphaSquared) * nl * nl)
        for azimuth in azimuths {
            let localLight = SIMD3<Double>(tangent * azimuth.x, tangent * azimuth.y, nl)
            let light = fixture.radiance(view.basis.worldDirection(localLight))
            diffuseIrradianceOverPi += light * (nl * solidAngleStep / Double.pi)

            let halfVectorSum = v + localLight
            let h = halfVectorSum / simd_length(halfVectorSum)
            let nh = max(0, h.z)
            let vh = max(0, simd_dot(v, h))
            guard nh > 0, vh > 0 else { continue }

            let distributionBase = nh * nh * (alphaSquared - 1) + 1
            let distribution = alphaSquared / (Double.pi * distributionBase * distributionBase)
            let gv = nv + sqrt(alphaSquared + (1 - alphaSquared) * nv * nv)
            let geometry = 4 * nl * nv / (gl * gv)
            let fresnel = f0 + (SIMD3<Double>(repeating: 1) - f0) * pow(1 - vh, 5)
            specular += light * fresnel * (distribution * geometry / (4 * nv) * solidAngleStep)
        }
    }

    let viewFresnel = f0 + (SIMD3<Double>(repeating: 1) - f0) * pow(1 - nv, 5)
    let diffuse = diffuseIrradianceOverPi * (SIMD3<Double>(repeating: 1) - viewFresnel)
        * probeBase * (1 - material.metallic)
    return specular + diffuse
}

// Evaluate the same factorization at the exact direction and roughness with
// more samples and no atlas, interpolation or FP16 quantization. This keeps
// lookup errors separate from the error caused by assuming N = V = R.
private func continuousSplit(
    _ fixture: ProbeFixture, _ material: ProbeMaterial, _ view: HeldView,
    diffuse: SIMD3<Double>
) -> SIMD3<Double> {
    let samples = sampleHalfVectors(roughness: material.roughness, count: 32_768)
    let reflection = SIMD3<Double>(-view.vector.x, -view.vector.y, view.nv)
    let reference = abs(reflection.y) < 0.99 ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(1, 0, 0)
    let tangent = simd_normalize(simd_cross(reference, reflection))
    let bitangent = simd_cross(reflection, tangent)
    var sum = SIMD3<Double>.zero
    var totalWeight = 0.0
    for h in samples {
        let nl = 2 * h.z * h.z - 1
        if nl > 0 {
            let direction = reflection * nl + tangent * (2 * h.z * h.x)
                + bitangent * (2 * h.z * h.y)
            sum += fixture.radiance(direction) * nl
            totalWeight += nl
        }
    }
    let radiance = sum / totalWeight
    let ab = integrateBRDF(nv: view.nv, roughness: material.roughness, samples: samples)
    let f0 =
        SIMD3<Double>(repeating: 0.04) * (1 - material.metallic) + probeBase * material.metallic
    let fv = f0 + (SIMD3<Double>(repeating: 1) - f0) * pow(1 - view.nv, 5)
    let indirectDiffuse =
        diffuse * (SIMD3<Double>(repeating: 1) - fv) * probeBase * (1 - material.metallic)
    return radiance * (f0 * ab.x + SIMD3<Double>(repeating: ab.y)) + indirectDiffuse
}

private struct PrefilterUniform {
    let base: SIMD4<Float>, diffuse: SIMD4<Float>, view: SIMD4<Float>
    let metallic: SIMD4<Float>, roughness: SIMD4<Float>
    let tangent: SIMD4<Float>, bitangent: SIMD4<Float>, normal: SIMD4<Float>
}
struct PrefilterFrame {
    let data: Data, gpuMS: Double, cpuMS: Double, waitMS: Double
}
final class PrefilterHarness {
    let queue: any MTLCommandQueue, reference: any MTLRenderPipelineState,
        filtered: any MTLRenderPipelineState
    let directional: (any MTLRenderPipelineState)?
    let output: any MTLTexture, readback: (any MTLBuffer)?, width: Int, height: Int
    init(
        device: any MTLDevice, width: Int, height: Int, readback: Bool,
        includeDirectional: Bool = false
    ) throws {
        guard
            (width == 384 && height == 128) || (width == 1280 && height == 720)
                || (width == 3840 && height == 2160),
            let queue = device.makeCommandQueue()
        else { throw PrefilterError.failed("fixed target dimensions or queue") }
        self.queue = queue
        self.width = width
        self.height = height
        let bytes = UInt64(
            width * height * 8 * (readback ? 2 : 1) + 3 * (probeBytes + filteredBytes) + lookupBytes
        )
        guard bytes <= 128 * 1024 * 1024, UInt64(width * height * 8) <= device.maxBufferLength,
            device.recommendedMaxWorkingSetSize == 0
                || bytes <= device.recommendedMaxWorkingSetSize / 4
        else {
            throw PrefilterError.failed("fixed resource budget")
        }
        let source = """
            #include <metal_stdlib>
            using namespace metal;

            struct SplitUniform {
                float4 base; float4 diffuse; float4 view; float4 metallic; float4 roughness;
                float4 tangent; float4 bitangent; float4 normal;
            };
            struct SplitOut { float4 position [[position]]; float2 uv; };
            vertex SplitOut split_vertex(uint vid [[vertex_id]]) {
                const float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};
                SplitOut o;o.position=float4(p[vid],0,1);o.uv=p[vid]*0.5+0.5;return o;
            }
            static uint split_panel(float x) {
                return x < 1.0f / 3.0f ? 0 : (x < 2.0f / 3.0f ? 1 : 2);
            }
            static float2 split_factors(uint panel, constant SplitUniform &u) {
                return float2(u.metallic[panel], u.roughness[panel]);
            }
            static float2 split_uv(float3 direction) {
                return float2(precise::atan2(direction.z,direction.x)*0.15915494309189535f+0.5f,
                              acos(clamp(direction.y,-1.0f,1.0f))*0.3183098861837907f);
            }
            static float3 split_world(float3 localDirection, constant SplitUniform &u) {
                return u.tangent.xyz*localDirection.x+u.bitangent.xyz*localDirection.y+u.normal.xyz*localDirection.z;
            }
            static float3 split_local(float3 worldDirection, constant SplitUniform &u) {
                return float3(dot(worldDirection,u.tangent.xyz),dot(worldDirection,u.bitangent.xyz),dot(worldDirection,u.normal.xyz));
            }
            static float3 split_source(texture2d<float> map,float3 direction,constant SplitUniform &u) {
                constexpr sampler s(coord::normalized,s_address::repeat,t_address::clamp_to_edge,filter::linear);
                return map.sample(s,split_uv(split_world(direction,u)),level(0.0f)).rgb;
            }
            static float3 split_diffuse(float3 base,float metallic,float3 f0,float nv,float3 irradiance) {
                float3 fv=f0+(1.0f-f0)*pow(1.0f-nv,5.0f);
                return irradiance*(1.0f-fv)*base*(1.0f-metallic);
            }
            fragment float4 split_reference(SplitOut in [[stage_in]],constant SplitUniform& u [[buffer(0)]],texture2d<float> map [[texture(0)]]) {
                float2 factors=split_factors(split_panel(in.uv.x), u);float metallic=factors.x,roughness=factors.y;
                float3 f0=mix(float3(0.04f),u.base.rgb,metallic),v=u.view.xyz,sum=float3(0);
                float nv=v.z,alpha=roughness*roughness,a2=alpha*alpha;
                for (uint i=0;i<64;++i) {
                    float x=(float(i)+0.5f)/64.0f,phi=6.283185307179586f*float(reverse_bits(i))*2.3283064365386963e-10f;
                    float nh=sqrt((1.0f-x)/(1.0f+(a2-1.0f)*x)),r=sqrt(max(0.0f,1.0f-nh*nh));
                    float3 h=float3(r*cos(phi),r*sin(phi),nh);float vh=dot(v,h);
                    if (vh>0 && nh>0) {
                        float3 l=2.0f*vh*h-v;float nl=l.z;
                        if (nl>0) {
                            float gl=nl+sqrt(a2+(1-a2)*nl*nl),gv=nv+sqrt(a2+(1-a2)*nv*nv);
                            float3 f=f0+(1.0f-f0)*pow(1.0f-vh,5.0f);
                            sum+=split_source(map,l,u)*f*(4.0f*nl*vh/(gl*gv*nh));
                        }
                    }
                }
                return float4(sum/64.0f+split_diffuse(u.base.rgb,metallic,f0,nv,u.diffuse.rgb),1);
            }
            static float3 split_filtered(texture2d<float> atlas,float3 direction,float roughness) {
                constexpr sampler s(coord::normalized,s_address::repeat,t_address::clamp_to_edge,filter::linear);
                const float levels[8]={0.05f,0.15f,0.30f,0.45f,0.60f,0.75f,0.90f,1.0f};
                uint lo=0;
                for(uint i=0;i<7;++i) if(roughness>=levels[i+1]) lo=i+1;
                uint hi=min(lo+1,7u);
                float blend=lo==hi ? 0.0f : saturate((roughness-levels[lo])/(levels[hi]-levels[lo]));
                float2 uv=split_uv(direction);uv.y=clamp(uv.y,0.5f/32.0f,31.5f/32.0f);
                float2 uv0=float2(uv.x,(float(lo)+uv.y)/8.0f),uv1=float2(uv.x,(float(hi)+uv.y)/8.0f);
                return mix(atlas.sample(s,uv0,level(0.0f)).rgb,atlas.sample(s,uv1,level(0.0f)).rgb,blend);
            }
            fragment float4 split_approximation(SplitOut in [[stage_in]],constant SplitUniform& u [[buffer(0)]],
                                                texture2d<float> atlas [[texture(0)]],texture2d<float> lut [[texture(1)]]) {
                constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::linear);
                float2 factors=split_factors(split_panel(in.uv.x), u);float metallic=factors.x,roughness=factors.y,nv=u.view.z;
                float3 f0=mix(float3(0.04f),u.base.rgb,metallic);
                // Canonicalize zero components before longitude sampling. The
                // normal-incidence control uses an exact cardinal direction.
                float3 r=split_world(float3(0.0f-u.view.x,0.0f-u.view.y,nv),u);
                float2 position=saturate((float2(nv,roughness)-0.05f)/0.95f);
                float2 uv=(position*63.0f+0.5f)/64.0f;
                float2 ab=lut.sample(s,uv,level(0.0f)).rg;
                float3 spec=split_filtered(atlas,r,roughness)*(f0*ab.x+ab.y);
                return float4(spec+split_diffuse(u.base.rgb,metallic,f0,nv,u.diffuse.rgb),1);
            }
            """
        let lib = try device.makeLibrary(
            source: source + (includeDirectional ? "\n" + DirectionalProbeSampling.shader : ""),
            options: nil)
        func pipeline(_ fragment: String) throws -> any MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor()
            p.vertexFunction = lib.makeFunction(name: "split_vertex")
            p.fragmentFunction = lib.makeFunction(name: fragment)
            p.colorAttachments[0].pixelFormat = .rgba16Float
            guard p.vertexFunction != nil, p.fragmentFunction != nil else {
                throw PrefilterError.failed("shader")
            }
            return try device.makeRenderPipelineState(descriptor: p)
        }
        reference = try pipeline("split_reference")
        filtered = try pipeline("split_approximation")
        directional = includeDirectional ? try pipeline("directional_sampling") : nil
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = .renderTarget
        desc.storageMode = .private
        guard let output = device.makeTexture(descriptor: desc) else {
            throw PrefilterError.failed("output")
        }
        self.output = output
        if readback {
            guard let b = device.makeBuffer(length: width * height * 8, options: .storageModeShared)
            else { throw PrefilterError.failed("readback") }
            self.readback = b
        } else {
            self.readback = nil
        }
    }
    func draw(
        source: any MTLTexture, filteredProbe: any MTLTexture, lut: any MTLTexture,
        diffuse: SIMD3<Double>,
        view: HeldView, useFiltered: Bool, materials: [ProbeMaterial] = probeMaterials,
        sampling: DirectionalProbeSampling? = nil
    ) throws -> PrefilterFrame {
        guard materials.count == 3 else {
            throw PrefilterError.failed("expected three material swatches")
        }
        let start = ProcessInfo.processInfo.systemUptime
        guard let command = queue.makeCommandBuffer() else {
            throw PrefilterError.failed("command")
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw PrefilterError.failed("encoder")
        }
        if sampling != nil {
            guard let directional else {
                throw PrefilterError.failed("directional benchmark is disabled")
            }
            encoder.setRenderPipelineState(directional)
        } else {
            encoder.setRenderPipelineState(useFiltered ? filtered : reference)
        }
        let v = view.vector
        var uniform = PrefilterUniform(
            base: SIMD4(0.8, 0.5, 0.2, 0),
            diffuse: SIMD4(Float(diffuse.x), Float(diffuse.y), Float(diffuse.z), 0),
            view: SIMD4(Float(v.x), Float(v.y), Float(v.z), 0),
            metallic: [
                Float(materials[0].metallic), Float(materials[1].metallic),
                Float(materials[2].metallic), 0,
            ],
            roughness: [
                Float(materials[0].roughness), Float(materials[1].roughness),
                Float(materials[2].roughness), 0,
            ],
            tangent: SIMD4(Float(view.basis.tangent.x), Float(view.basis.tangent.y),
                           Float(view.basis.tangent.z), 0),
            bitangent: SIMD4(Float(view.basis.bitangent.x), Float(view.basis.bitangent.y),
                             Float(view.basis.bitangent.z), 0),
            normal: SIMD4(Float(view.basis.normal.x), Float(view.basis.normal.y),
                          Float(view.basis.normal.z), 0))
        encoder.setFragmentBytes(&uniform, length: MemoryLayout<PrefilterUniform>.stride, index: 0)
        if let sampling {
            var light = sampling.uniform
            encoder.setFragmentBytes(
                &light, length: MemoryLayout<DirectionalProbeSampling.LightUniform>.stride, index: 1
            )
            encoder.setFragmentBuffer(sampling.directions, offset: 0, index: 2)
        } else {
            encoder.setFragmentTexture(useFiltered ? filteredProbe : source, index: 0)
        }
        if useFiltered || sampling != nil { encoder.setFragmentTexture(lut, index: 1) }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        let encoded = ProcessInfo.processInfo.systemUptime
        if let readback {
            guard let blit = command.makeBlitCommandEncoder() else {
                throw PrefilterError.failed("blit")
            }
            blit.copy(
                from: output, sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: width, height: height, depth: 1), to: readback,
                destinationOffset: 0,
                destinationBytesPerRow: width * 8, destinationBytesPerImage: width * height * 8)
            blit.endEncoding()
        }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw PrefilterError.failed("GPU completion") }
        let done = ProcessInfo.processInfo.systemUptime
        return PrefilterFrame(
            data: readback.map { Data(bytes: $0.contents(), count: width * height * 8) } ?? Data(),
            gpuMS: (command.gpuEndTime - command.gpuStartTime) * 1000,
            cpuMS: (encoded - start) * 1000,
            waitMS: (done - encoded) * 1000)
    }
}

func within(
    _ value: SIMD3<Double>, _ reference: SIMD3<Double>, absolute: Double, relative: Double
) -> Bool {
    (0..<3).allSatisfy { channel in
        value[channel].isFinite && reference[channel].isFinite
            && abs(value[channel] - reference[channel])
                <= max(absolute, relative * abs(reference[channel]))
    }
}

private struct PrefilterInputs {
    let source: any MTLTexture
    let atlas: any MTLTexture
    let lookup: any MTLTexture
    let diffuse: SIMD3<Double>

    func draw(_ harness: PrefilterHarness, view: HeldView, filtered: Bool) throws -> PrefilterFrame
    {
        try harness.draw(
            source: source, filteredProbe: atlas, lut: lookup, diffuse: diffuse,
            view: view, useFiltered: filtered)
    }
}

private func prefilterTiming(
    device: any MTLDevice, inputs: PrefilterInputs, width: Int, height: Int
) throws -> [String: [Double]] {
    let harness = try PrefilterHarness(
        device: device, width: width, height: height, readback: false)
    var reference = [PrefilterFrame]()
    var filtered = [PrefilterFrame]()
    for pair in 0..<40 {
        let view = heldViews[1 + pair % (heldViews.count - 1)]
        let order = pair.isMultiple(of: 2) ? [false, true] : [true, false]
        for candidate in order {
            let frame = try inputs.draw(harness, view: view, filtered: candidate)
            if pair >= 8 {
                if candidate { filtered.append(frame) } else { reference.append(frame) }
            }
        }
    }
    func stats(_ values: [Double]) throws -> [Double] {
        guard let stats = FrameStatistics(milliseconds: values) else {
            throw PrefilterError.failed("no usable timing samples")
        }
        return [
            stats.medianMilliseconds, stats.p95Milliseconds, stats.p99Milliseconds,
            stats.maxMilliseconds,
        ]
    }
    return [
        "referenceGPU": try stats(reference.map(\.gpuMS)),
        "filteredGPU": try stats(filtered.map(\.gpuMS)),
        "referenceEncode": try stats(reference.map(\.cpuMS)),
        "filteredEncode": try stats(filtered.map(\.cpuMS)),
        "referenceWait": try stats(reference.map(\.waitMS)),
        "filteredWait": try stats(filtered.map(\.waitMS)),
    ]
}

private struct PrefilterMeasurement: Encodable {
    let fixture: String, view: String, material: String
    let nDotV: Double
    let reference64: SIMD3<Double>, filtered: SIMD3<Double>, cpu131072: SIMD3<Double>,
        cpu32768: SIMD3<Double>
    let hemisphere524288: SIMD3<Double>, hemisphere2097152: SIMD3<Double>
    let hemisphere8388608: SIMD3<Double>?
    let hemisphereSamples: Int
    let continuousSplit: SIMD3<Double>
    let referencePassed: Bool, filteredPassed: Bool, continuousSplitPassed: Bool, converged: Bool
    let hemisphereConverged: Bool, independentOracleAgreed: Bool

    var label: String { "\(fixture)/\(view)/\(material)" }
}

private func prefilterEvidenceURL(
    _ directory: URL, fixture: ProbeFixture, view: HeldView, result: String
) -> URL {
    directory.appendingPathComponent("prefilter-\(fixture.rawValue)-\(view.name)-\(result).ppm")
}

func runPrefilterReport(evidenceDirectory: URL? = nil) throws {
    let manifest = "prefilter-manifest.json"
    if let directory = evidenceDirectory {
        var isDirectory: ObjCBool = false
        let outputs =
            ProbeFixture.allCases.flatMap { fixture in
                heldViews.flatMap { view in
                    ["reference", "split"].map {
                        prefilterEvidenceURL(directory, fixture: fixture, view: view, result: $0)
                    }
                }
            } + [directory.appendingPathComponent(manifest)]
        guard directory.path.utf8.count <= 4096,
            FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
            isDirectory.boolValue,
            outputs.allSatisfy({ !FileManager.default.fileExists(atPath: $0.path) })
        else {
            throw PrefilterError.failed(
                "evidence directory must exist and contain none of the output names")
        }
    }
    guard let device = MTLCreateSystemDefaultDevice() else {
        throw PrefilterError.failed("Metal unavailable")
    }
    let sources = try Dictionary(
        uniqueKeysWithValues: ProbeFixture.allCases.map {
            ($0, try makeProbe(device: device, fixture: $0))
        })
    let bakeStart = ProcessInfo.processInfo.systemUptime
    let profiles = makeProfiles()
    let atlases = try Dictionary(
        uniqueKeysWithValues: ProbeFixture.allCases.map {
            ($0, try makeFilteredProbe(device: device, fixture: $0, profiles: profiles))
        })
    let lookup = try makeBRDFLookup(device: device)
    let bakeMS = (ProcessInfo.processInfo.systemUptime - bakeStart) * 1000
    let irradiance = Dictionary(
        uniqueKeysWithValues: ProbeFixture.allCases.map {
            ($0, probeDiffuseIrradiance($0, count: 8192))
        })
    func inputs(for fixture: ProbeFixture) throws -> PrefilterInputs {
        guard let source = sources[fixture], let atlas = atlases[fixture],
            let diffuse = irradiance[fixture]
        else {
            throw PrefilterError.failed("missing probe fixture")
        }
        return PrefilterInputs(source: source, atlas: atlas, lookup: lookup, diffuse: diffuse)
    }
    let harness = try PrefilterHarness(device: device, width: 384, height: 128, readback: true)
    let previous = try ProbeHarness(device: device, width: 384, height: 128, readback: true)
    var measurements = [PrefilterMeasurement]()
    var normalParity = 0.0
    for fixture in ProbeFixture.allCases {
        let input = try inputs(for: fixture)
        let original = try previous.draw(
            fixture: fixture, probe: input.source, diffuse: input.diffuse, imageBased: true)
        for view in heldViews {
            let gpuReference = try input.draw(harness, view: view, filtered: false)
            let candidate = try input.draw(harness, view: view, filtered: true)
            if let directory = evidenceDirectory {
                for (name, data) in [("reference", gpuReference.data), ("split", candidate.data)] {
                    let destination = prefilterEvidenceURL(
                        directory, fixture: fixture, view: view, result: name)
                    try probePPM(data).write(to: destination, options: .withoutOverwriting)
                }
            }
            for (index, material) in probeMaterials.enumerated() {
                let reference = probePixel(gpuReference.data, material: index)
                let filtered = probePixel(candidate.data, material: index)
                let cpu = viewOracle(fixture, material, view, count: 131_072)
                let coarse = viewOracle(fixture, material, view, count: 32_768)
                let hemisphereCoarse = hemisphereQuadratureOracle(
                    fixture, material, view, polarCount: 512, azimuthCount: 1024
                )
                let hemisphere = hemisphereQuadratureOracle(
                    fixture, material, view, polarCount: 1024, azimuthCount: 2048
                )
                let hemisphereNeedsRefinement = !within(
                    hemisphereCoarse, hemisphere, absolute: 0.01, relative: 0.05
                )
                let hemisphereRefined = hemisphereNeedsRefinement
                    ? hemisphereQuadratureOracle(
                        fixture, material, view, polarCount: 2048, azimuthCount: 4096
                    )
                    : nil
                let hemisphereReference = hemisphereRefined ?? hemisphere
                let hemisphereConverged = hemisphereRefined.map {
                    within(hemisphere, $0, absolute: 0.01, relative: 0.05)
                } ?? !hemisphereNeedsRefinement
                let continuous = continuousSplit(fixture, material, view, diffuse: input.diffuse)
                guard
                    [reference, filtered, cpu, coarse, hemisphereCoarse, hemisphere, hemisphereReference, continuous].allSatisfy({
                        $0.x.isFinite && $0.y.isFinite && $0.z.isFinite
                    })
                else { throw PrefilterError.failed("nonfinite radiance") }
                if view.nv == 1 {
                    normalParity = max(
                        normalParity,
                        probeDistance(reference, probePixel(original.data, material: index)))
                }
                let measurement = PrefilterMeasurement(
                    fixture: fixture.rawValue, view: view.name, material: material.label,
                    nDotV: view.nv,
                    reference64: reference, filtered: filtered, cpu131072: cpu, cpu32768: coarse,
                    hemisphere524288: hemisphereCoarse, hemisphere2097152: hemisphere,
                    hemisphere8388608: hemisphereRefined,
                    hemisphereSamples: hemisphereRefined == nil ? 2_097_152 : 8_388_608,
                    continuousSplit: continuous,
                    referencePassed: within(reference, cpu, absolute: 0.02, relative: 0.05),
                    filteredPassed: within(filtered, cpu, absolute: 0.02, relative: 0.05),
                    continuousSplitPassed: within(continuous, cpu, absolute: 0.02, relative: 0.05),
                    converged: within(coarse, cpu, absolute: 0.01, relative: 0.05),
                    hemisphereConverged: hemisphereConverged,
                    independentOracleAgreed: within(cpu, hemisphereReference, absolute: 0.02, relative: 0.05))
                measurements.append(measurement)
                let status = measurement.filteredPassed ? "PASS" : "FAIL"
                print(
                    "\(measurement.label) GPU64 \(reference), split \(filtered), CPU half-vector \(cpu), "
                        + "CPU hemisphere \(hemisphereReference) (\(measurement.hemisphereSamples) samples), "
                        + "split quality \(status)"
                )
            }
        }
    }
    let convergenceFailures = measurements.filter { !$0.converged }
    let referenceFailures = measurements.filter { !$0.referencePassed }
    let filteredFailures = measurements.filter { !$0.filteredPassed }
    let continuousFailures = measurements.filter { !$0.continuousSplitPassed }
    let hemisphereConvergenceFailures = measurements.filter { !$0.hemisphereConverged }
    let independentOracleFailures = measurements.filter { !$0.independentOracleAgreed }
    print("Normal GPU64 max channel delta from previous benchmark \(normalParity)")
    guard normalParity < 0.01, convergenceFailures.isEmpty,
        hemisphereConvergenceFailures.isEmpty, independentOracleFailures.isEmpty
    else {
        throw PrefilterError.failed(
            "reference parity or numerical convergence failed; half-vector \(convergenceFailures.map(\.label)), "
                + "hemisphere convergence \(hemisphereConvergenceFailures.map(\.label)), "
                + "oracle disagreement \(independentOracleFailures.map(\.label))")
    }
    let timingInputs = try inputs(for: .offAxis)
    let timing720 = try prefilterTiming(
        device: device, inputs: timingInputs, width: 1280, height: 720)
    let timing4K = try prefilterTiming(
        device: device, inputs: timingInputs, width: 3840, height: 2160)
    print(
        "Device \(device.name), CPU bake \(bakeMS) ms, source \(probeBytes) bytes per probe, filtered atlas \(filteredBytes) bytes per probe, shared lookup \(lookupBytes) bytes"
    )
    print("1280x720 p50/p95/p99/max ms \(timing720)")
    print("3840x2160 p50/p95/p99/max ms \(timing4K)")
    print(
        "Continuous split sum missed \(continuousFailures.count)/\(measurements.count) quality checks"
    )
    print(
        "Independent hemisphere quadrature: 524,288 → 2,097,152 samples per case, "
            + "selectively refined to 8,388,608; "
            + "convergence failures \(hemisphereConvergenceFailures.count), "
            + "disagreements with half-vector oracle \(independentOracleFailures.count)"
    )
    print("GPU64 missed \(referenceFailures.count)/\(measurements.count) quality checks")
    print(
        "Split sum missed \(filteredFailures.count)/\(measurements.count) quality checks: \(filteredFailures.map(\.label))"
    )
    print(
        "Split-sum quality gate \(filteredFailures.isEmpty ? "PASSED" : "FAILED"). Offscreen benchmark report only."
    )
    if let directory = evidenceDirectory {
        let encoder = JSONEncoder()
        let results = try JSONSerialization.jsonObject(with: encoder.encode(measurements))
        let data: [String: Any] = [
            "device": device.name, "measurements": results, "normalReferenceMaxDelta": normalParity,
            "gpu64QualityFailures": referenceFailures.count,
            "splitQualityFailures": filteredFailures.count,
            "continuousSplitQualityFailures": continuousFailures.count,
            "hemisphereConvergenceFailures": hemisphereConvergenceFailures.count,
            "independentOracleFailures": independentOracleFailures.count,
            "bakeMilliseconds": bakeMS, "sourceProbeBytesEach": probeBytes,
            "filteredProbeBytesEach": filteredBytes,
            "brdfLookupBytes": lookupBytes, "timing720": timing720, "timing4k": timing4K,
        ]
        let json = try JSONSerialization.data(
            withJSONObject: data, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: directory.appendingPathComponent(manifest), options: .withoutOverwriting)
    }
}
