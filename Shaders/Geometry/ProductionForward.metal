#include <metal_stdlib>
using namespace metal;

constant float kProdPi = 3.14159265358979323846f;
constant float kProdInvPi = 0.31830988618379067154f;

struct ProdCameraUniform {
    float4x4 view;
    float4x4 viewProjection;
    float4x4 lightViewProjection;
    float4 eyeWorld;          // xyz = world eye position, w = shadow enabled (0 or 1)
    float4 sunDirection;      // xyz = toward light (unit), w = shadow bias
    float4 sunColorIntensity; // rgb = linear color, w = intensity
    float4 skyZenith;         // rgb = upper hemisphere radiance, w = ibl intensity
    float4 skyHorizon;        // rgb = lower hemisphere radiance, w = ibl cubemap enabled (0 or 1)
};

struct ProdVertex {
    float4 position; // xyz = object-space position
    float4 normal;   // xyz = object-space unit normal
    float4 uv;       // xy = texture coordinates
};

struct ProdInstance {
    float4x4 model;
    float4 tint;         // rgb = albedo multiplier, a = unused
    uint4 metadata;      // x = materialIndex, yzw = reserved
};

struct ProdMaterial {
    float4 baseColor;    // rgb = linear base color, a = alpha (1 opaque)
    float4 pbr;          // x = metallic, y = roughness, z = ao, w = unused
    float4 emissive;     // rgb = linear emissive radiance, w = unused
};

struct ProdClusterGridParams {
    uint clustersX;
    uint clustersY;
    uint clustersZ;
    uint viewportWidth;
    uint viewportHeight;
    float nearMeters;
    float farMeters;
    float inverseLogRatio;
};

struct ProdClusterRange {
    uint offset;
    uint count;
};

struct ProdLocalLight {
    float4 positionAndRange;   // xyz = view-space position, w = range meters
    float4 colorAndIntensity;  // rgb = linear color, w = intensity
    float4 directionAndOuter;  // xyz = view-space spot direction, w = outer cos (-1 for point)
    float4 innerAndReserved;   // x = inner cos
};

struct ProdVarying {
    float4 position [[position]];
    float3 worldPos;
    float3 worldNormal;
    float3 viewPos;
    float3 viewNormal;
    float4 shadowCoord;
    float2 uv;
    float3 tint;
    uint materialIndex [[flat]];
};

static inline float prod_ggx_ndf(float nDotH, float roughness) {
    const float a = max(roughness * roughness, 0.002f);
    const float a2 = a * a;
    const float d = (nDotH * nDotH) * (a2 - 1.0f) + 1.0f;
    return a2 / max(kProdPi * d * d, 1e-7f);
}

static inline float prod_smith_g1(float nDotX, float roughness) {
    const float r = roughness + 1.0f;
    const float k = (r * r) * 0.125f;
    return nDotX / max(nDotX * (1.0f - k) + k, 1e-6f);
}

static inline float3 prod_fresnel_schlick(float cosTheta, float3 f0) {
    const float m = clamp(1.0f - cosTheta, 0.0f, 1.0f);
    const float m2 = m * m;
    return f0 + (1.0f - f0) * (m2 * m2 * m);
}

static inline float3 prod_fresnel_schlick_roughness(float cosTheta, float3 f0, float roughness) {
    const float m = clamp(1.0f - cosTheta, 0.0f, 1.0f);
    const float m2 = m * m;
    return f0 + (max(float3(1.0f - roughness), f0) - f0) * (m2 * m2 * m);
}

static inline float3 prod_eval_direct_pbr(float3 n, float3 v, float3 l,
                                          float3 albedo, float metallic, float roughness,
                                          float3 radiance) {
    const float nDotL = max(dot(n, l), 0.0f);
    const float nDotV = max(dot(n, v), 1e-4f);
    if (nDotL <= 0.0f) return 0.0f;

    const float3 h = normalize(v + l);
    const float nDotH = max(dot(n, h), 0.0f);
    const float vDotH = max(dot(v, h), 0.0f);

    const float3 f0 = mix(float3(0.04f), albedo, metallic);
    const float3 f = prod_fresnel_schlick(vDotH, f0);
    const float d = prod_ggx_ndf(nDotH, roughness);
    const float g = prod_smith_g1(nDotV, roughness) * prod_smith_g1(nDotL, roughness);

    const float3 spec = (d * g * f) / max(4.0f * nDotV * nDotL, 1e-5f);
    const float3 kd = (1.0f - f) * (1.0f - metallic);
    return (kd * albedo * kProdInvPi + spec) * radiance * nDotL;
}

static inline uint prod_cluster_index(constant ProdClusterGridParams& p, float2 fragXY, float viewDepth) {
    const float u = clamp(fragXY.x / max(float(p.viewportWidth), 1.0f), 0.0f, 0.999999f);
    // Flip Y to match NDC bottom-up cluster coordinates built by ClusteredLightGrid.
    const float v = clamp(1.0f - fragXY.y / max(float(p.viewportHeight), 1.0f), 0.0f, 0.999999f);
    const uint cx = min(uint(u * float(p.clustersX)), p.clustersX - 1u);
    const uint cy = min(uint(v * float(p.clustersY)), p.clustersY - 1u);
    const float clampedDepth = clamp(viewDepth, p.nearMeters, p.farMeters);
    const float normZ = log(clampedDepth / p.nearMeters) * p.inverseLogRatio;
    const uint cz = min(uint(clamp(normZ, 0.0f, 0.999999f) * float(p.clustersZ)), p.clustersZ - 1u);
    return (cz * p.clustersY + cy) * p.clustersX + cx;
}

static inline float prod_shadow_pcf(depth2d<float, access::sample> shadowMap,
                                    float4 shadowCoord, float bias) {
    if (shadowCoord.w <= 0.0f) return 1.0f;
    const float3 ndc = shadowCoord.xyz / shadowCoord.w;
    if (ndc.x < -1.0f || ndc.x > 1.0f || ndc.y < -1.0f || ndc.y > 1.0f || ndc.z < 0.0f || ndc.z > 1.0f) {
        return 1.0f;
    }
    const float2 uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    const float compareDepth = ndc.z - bias;
    const float2 texel = 1.0f / float2(shadowMap.get_width(), shadowMap.get_height());
    constexpr sampler shadowSampler(filter::linear, compare_func::less_equal, address::clamp_to_edge);
    float sum = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            sum += shadowMap.sample_compare(shadowSampler, uv + float2(dx, dy) * texel, compareDepth);
        }
    }
    return sum * (1.0f / 9.0f);
}

vertex ProdVarying production_forward_vertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant ProdCameraUniform& camera [[buffer(0)]],
    constant ProdVertex* vertices [[buffer(1)]],
    constant ProdInstance* instances [[buffer(2)]],
    constant uint* visibleIndices [[buffer(3)]],
    constant uint& batchBaseOffset [[buffer(4)]]) {
    const uint instanceIndex = visibleIndices[batchBaseOffset + iid];
    const ProdInstance inst = instances[instanceIndex];
    const ProdVertex vtx = vertices[vid];

    const float4 worldPos = inst.model * float4(vtx.position.xyz, 1.0f);
    const float3x3 normalMat = float3x3(inst.model[0].xyz, inst.model[1].xyz, inst.model[2].xyz);
    const float3 worldNormal = normalize(normalMat * vtx.normal.xyz);
    const float4 viewPos = camera.view * worldPos;
    const float3x3 viewRot = float3x3(camera.view[0].xyz, camera.view[1].xyz, camera.view[2].xyz);

    ProdVarying out;
    out.position = camera.viewProjection * worldPos;
    out.worldPos = worldPos.xyz;
    out.worldNormal = worldNormal;
    out.viewPos = viewPos.xyz;
    out.viewNormal = normalize(viewRot * worldNormal);
    out.shadowCoord = camera.lightViewProjection * worldPos;
    out.uv = vtx.uv.xy;
    out.tint = inst.tint.rgb;
    out.materialIndex = inst.metadata.x;
    return out;
}

fragment float4 production_forward_fragment(
    ProdVarying in [[stage_in]],
    constant ProdCameraUniform& camera [[buffer(0)]],
    constant ProdMaterial* materials [[buffer(1)]],
    constant ProdClusterGridParams& clusterParams [[buffer(2)]],
    constant ProdClusterRange* clusterRanges [[buffer(3)]],
    constant ushort* clusterLightIndices [[buffer(4)]],
    constant ProdLocalLight* localLights [[buffer(5)]],
    texture2d<half, access::sample> brdfLUT [[texture(0)]],
    depth2d<float, access::sample> shadowMap [[texture(1)]],
    texturecube<half, access::sample> specCube [[texture(2)]]) {
    const ProdMaterial mat = materials[in.materialIndex];
    const float3 albedo = max(mat.baseColor.rgb * in.tint, 0.0f);
    const float metallic = clamp(mat.pbr.x, 0.0f, 1.0f);
    const float roughness = clamp(mat.pbr.y, 0.04f, 1.0f);
    const float ao = clamp(mat.pbr.z, 0.0f, 1.0f);

    const float3 nW = normalize(in.worldNormal);
    const float3 vW = normalize(camera.eyeWorld.xyz - in.worldPos);
    const float3 nV = normalize(in.viewNormal);
    const float3 vV = normalize(-in.viewPos);

    // 1. Directional key light with optional PCF 3x3 shadow map.
    float3 color = 0.0f;
    if (camera.sunColorIntensity.w > 0.0f) {
        const float shadow = camera.eyeWorld.w > 0.5f
            ? prod_shadow_pcf(shadowMap, in.shadowCoord, camera.sunDirection.w)
            : 1.0f;
        const float3 sunRadiance = camera.sunColorIntensity.rgb * (camera.sunColorIntensity.w * shadow);
        color += prod_eval_direct_pbr(nW, vW, normalize(camera.sunDirection.xyz),
                                      albedo, metallic, roughness, sunRadiance);
    }

    // 2. Clustered dynamic local lights (up to 1,024 per view).
    if (clusterParams.clustersX > 0u) {
        const float viewDepth = max(-in.viewPos.z, clusterParams.nearMeters);
        const uint cid = prod_cluster_index(clusterParams, in.position.xy, viewDepth);
        const ProdClusterRange range = clusterRanges[cid];
        for (uint i = 0u; i < range.count; ++i) {
            const ProdLocalLight light = localLights[clusterLightIndices[range.offset + i]];
            const float3 toLight = light.positionAndRange.xyz - in.viewPos;
            const float distSq = dot(toLight, toLight);
            const float rangeM = light.positionAndRange.w;
            const float rangeSq = rangeM * rangeM;
            if (distSq >= rangeSq || distSq <= 1e-8f) continue;

            const float dist = sqrt(distSq);
            const float3 lV = toLight / dist;
            const float ratio = distSq / rangeSq;
            const float window = max(1.0f - ratio * ratio, 0.0f);
            float atten = (window * window) / max(distSq, 1e-4f);

            const float outerCos = light.directionAndOuter.w;
            if (outerCos > -1.0f) {
                const float innerCos = light.innerAndReserved.x;
                const float cosAngle = dot(-lV, light.directionAndOuter.xyz);
                atten *= clamp((cosAngle - outerCos) / max(innerCos - outerCos, 1e-5f), 0.0f, 1.0f);
            }
            if (atten > 0.0f) {
                const float3 rad = light.colorAndIntensity.rgb * (light.colorAndIntensity.w * atten);
                color += prod_eval_direct_pbr(nV, vV, lV, albedo, metallic, roughness, rad);
            }
        }
    }

    // 3. Split-sum IBL using the rg16Float GGX DFG BRDF LUT and optional prefiltered cubemap.
    const float iblIntensity = camera.skyZenith.w;
    if (iblIntensity > 0.0f) {
        const float nDotV = clamp(dot(nW, vW), 0.0f, 1.0f);
        const float3 f0 = mix(float3(0.04f), albedo, metallic);
        const float3 f = prod_fresnel_schlick_roughness(nDotV, f0, roughness);
        const float3 kd = (1.0f - f) * (1.0f - metallic);

        const float hemi = nW.y * 0.5f + 0.5f;
        const float3 diffuseEnv = mix(camera.skyHorizon.rgb, camera.skyZenith.rgb, hemi);
        const float3 rW = reflect(-vW, nW);
        const float specHemi = rW.y * 0.5f + 0.5f;

        constexpr sampler linearClamp(filter::linear, mip_filter::linear, address::clamp_to_edge);
        const float maxMip = float(max(int(specCube.get_num_mip_levels()) - 1, 0));
        const float3 prefiltered = camera.skyHorizon.w > 0.5f
            ? float3(specCube.sample(linearClamp, rW, level(roughness * maxMip)).rgb)
            : mix(camera.skyHorizon.rgb, camera.skyZenith.rgb, specHemi);

        const float2 brdf = float2(brdfLUT.sample(linearClamp, float2(nDotV, roughness)).rg);
        const float3 specular = prefiltered * (f * brdf.x + brdf.y);
        const float3 diffuse = kd * albedo * diffuseEnv;
        color += (diffuse + specular) * (iblIntensity * ao);
    }

    // 4. Emissive surface output.
    color += max(mat.emissive.rgb, 0.0f);
    return float4(max(color, 0.0f), 1.0f);
}

// Simple depth-only vertex entry for indirect shadow caster passes.
vertex float4 production_shadow_vertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant float4x4& lightViewProjection [[buffer(0)]],
    constant ProdVertex* vertices [[buffer(1)]],
    constant ProdInstance* instances [[buffer(2)]],
    constant uint* visibleIndices [[buffer(3)]],
    constant uint& batchBaseOffset [[buffer(4)]]) {
    const ProdInstance inst = instances[visibleIndices[batchBaseOffset + iid]];
    const ProdVertex vtx = vertices[vid];
    return lightViewProjection * (inst.model * float4(vtx.position.xyz, 1.0f));
}
