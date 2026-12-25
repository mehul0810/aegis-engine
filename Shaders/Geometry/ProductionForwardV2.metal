#include <metal_stdlib>
using namespace metal;

constant float kV2Pi = 3.14159265358979323846f;
constant float kV2InvPi = 0.31830988618379067154f;

struct ProdV2Camera {
    float4x4 view;
    float4x4 viewProjection;
    float4x4 previousViewProjection;
    float4 eyeWorld;            // xyz = eye world, w = viewportWidth
    float4 viewportAndFlags;    // x = viewportHeight, y = csmEnabled (0/1), z = probeGIEnabled (0/1), w = specCubeEnabled (0/1)
    float4 sunDirection;        // xyz = toward light (unit), w = shadow bias
    float4 sunColorIntensity;   // rgb = linear color, w = intensity
    float4 skyZenith;           // rgb = upper hemisphere, w = ibl intensity
    float4 skyHorizon;          // rgb = lower hemisphere, w = reserved
};

struct ProdV2Vertex {
    float4 position; // xyz = object-space position
    float4 normal;   // xyz = object-space unit normal
    float4 tangent;  // xyz = object-space unit tangent, w = handedness (+1 / -1)
    float4 uv;       // xy = texture coordinates
};

struct ProdV2Instance {
    float4x4 model;
    float4x4 previousModel;
    float4 tint;     // rgb = albedo multiplier, a = unused
    uint4 metadata;  // x = materialIndex
};

struct ProdV2Material {
    float4 baseColor;    // rgb = linear albedo fallback
    float4 pbr;          // x = metallic, y = roughness, z = ao, w = normalScale
    float4 emissive;     // rgb = linear emissive fallback
    int4 textureIndices; // x = albedo, y = normal, z = orm (R=AO,G=rough,B=metal), w = emissive (-1 = none)
};

struct ProdV2Cascades {
    float4x4 lightViewProjection[4];
    float4 splitFarMeters; // x,y,z,w = far plane of cascades 0..3
    uint4 countsAndBlend;  // x = cascadeCount (1..4), y = as_type<uint>(blendFraction)
};

struct ProdV2ProbeGrid {
    float4 originAndBias;   // xyz = origin, w = normalBiasMeters
    float4 spacingAndPad;   // xyz = spacing, w = reserved
    uint4 counts;           // x,y,z = probe counts, w = enabled (0/1)
};

struct ProdV2ClusterParams {
    uint clustersX;
    uint clustersY;
    uint clustersZ;
    uint viewportWidth;
    uint viewportHeight;
    float nearMeters;
    float farMeters;
    float inverseLogRatio;
};

struct ProdV2ClusterRange {
    uint offset;
    uint count;
};

struct ProdV2LocalLight {
    float4 positionAndRange;
    float4 colorAndIntensity;
    float4 directionAndOuter;
    float4 innerAndReserved;
};

struct ProdV2Varying {
    float4 position [[position]];
    float4 currentClip;
    float4 previousClip;
    float3 worldPos;
    float3 worldNormal;
    float4 worldTangent;
    float3 viewPos;
    float3 viewNormal;
    float2 uv;
    float3 tint;
    uint materialIndex [[flat]];
};

struct ProdV2Output {
    float4 color [[color(0)]];
    half2 velocity [[color(1)]];
    half ssrMask [[color(2)]];
};

static inline float v2_ggx_ndf(float nDotH, float roughness) {
    const float a = max(roughness * roughness, 0.002f);
    const float a2 = a * a;
    const float d = (nDotH * nDotH) * (a2 - 1.0f) + 1.0f;
    return a2 / max(kV2Pi * d * d, 1e-7f);
}

static inline float v2_smith_g1(float nDotX, float roughness) {
    const float r = roughness + 1.0f;
    const float k = (r * r) * 0.125f;
    return nDotX / max(nDotX * (1.0f - k) + k, 1e-6f);
}

static inline float3 v2_fresnel_schlick(float cosTheta, float3 f0) {
    const float m = clamp(1.0f - cosTheta, 0.0f, 1.0f);
    const float m2 = m * m;
    return f0 + (1.0f - f0) * (m2 * m2 * m);
}

static inline float3 v2_fresnel_schlick_roughness(float cosTheta, float3 f0, float roughness) {
    const float m = clamp(1.0f - cosTheta, 0.0f, 1.0f);
    const float m2 = m * m;
    return f0 + (max(float3(1.0f - roughness), f0) - f0) * (m2 * m2 * m);
}

static inline float3 v2_direct_pbr(float3 n, float3 v, float3 l,
                                   float3 albedo, float metallic, float roughness,
                                   float3 radiance) {
    const float nDotL = max(dot(n, l), 0.0f);
    const float nDotV = max(dot(n, v), 1e-4f);
    if (nDotL <= 0.0f) return 0.0f;
    const float3 h = normalize(v + l);
    const float nDotH = max(dot(n, h), 0.0f);
    const float vDotH = max(dot(v, h), 0.0f);
    const float3 f0 = mix(float3(0.04f), albedo, metallic);
    const float3 f = v2_fresnel_schlick(vDotH, f0);
    const float d = v2_ggx_ndf(nDotH, roughness);
    const float g = v2_smith_g1(nDotV, roughness) * v2_smith_g1(nDotL, roughness);
    const float3 spec = (d * g * f) / max(4.0f * nDotV * nDotL, 1e-5f);
    const float3 kd = (1.0f - f) * (1.0f - metallic);
    return (kd * albedo * kV2InvPi + spec) * radiance * nDotL;
}

static inline float v2_sample_cascade_pcf(depth2d_array<float, access::sample> shadowArray,
                                          float4x4 lvp, float3 worldPos, uint slice, float bias) {
    const float4 clip = lvp * float4(worldPos, 1.0f);
    if (clip.w <= 0.0f) return 1.0f;
    const float3 ndc = clip.xyz / clip.w;
    if (ndc.x < -1.0f || ndc.x > 1.0f || ndc.y < -1.0f || ndc.y > 1.0f || ndc.z < 0.0f || ndc.z > 1.0f) {
        return 1.0f;
    }
    const float2 uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    const float depth = ndc.z - bias;
    const float2 texel = 1.0f / float2(shadowArray.get_width(), shadowArray.get_height());
    constexpr sampler s(filter::linear, compare_func::less_equal, address::clamp_to_edge);
    float sum = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            sum += shadowArray.sample_compare(s, uv + float2(dx, dy) * texel, slice, depth);
        }
    }
    return sum * (1.0f / 9.0f);
}

static inline float v2_eval_csm(depth2d_array<float, access::sample> shadowArray,
                                constant ProdV2Cascades& csm,
                                float3 worldPos, float viewDepth, float bias, float nDotL) {
    const float slopeBias = max(bias * (1.0f - clamp(nDotL, 0.0f, 1.0f)) * 1.8f, bias * 0.35f);
    const uint count = min(max(csm.countsAndBlend.x, 1u), 4u);
    uint idx = count - 1u;
    for (uint i = 0u; i < count; ++i) {
        if (viewDepth <= csm.splitFarMeters[i]) { idx = i; break; }
    }
    float shadow = v2_sample_cascade_pcf(shadowArray, csm.lightViewProjection[idx], worldPos, idx, slopeBias);
    const float blendFrac = clamp(as_type<float>(csm.countsAndBlend.y), 0.0f, 0.5f);
    if (blendFrac > 0.0f && idx + 1u < count) {
        const float splitFar = csm.splitFarMeters[idx];
        const float blendWidth = splitFar * blendFrac;
        const float t = clamp((viewDepth - (splitFar - blendWidth)) / max(blendWidth, 1e-4f), 0.0f, 1.0f);
        if (t > 0.0f) {
            const float next = v2_sample_cascade_pcf(shadowArray, csm.lightViewProjection[idx + 1u], worldPos, idx + 1u, slopeBias);
            shadow = mix(shadow, next, t);
        }
    }
    return shadow;
}

static inline float3 v2_eval_sh_probe(constant float4* probeSH, uint probeIdx, float3 n) {
    const uint base = probeIdx * 9u;
    float3 r = probeSH[base + 0u].rgb * 0.282095f;
    r += probeSH[base + 1u].rgb * (0.488603f * n.y);
    r += probeSH[base + 2u].rgb * (0.488603f * n.z);
    r += probeSH[base + 3u].rgb * (0.488603f * n.x);
    r += probeSH[base + 4u].rgb * (1.092548f * n.x * n.y);
    r += probeSH[base + 5u].rgb * (1.092548f * n.y * n.z);
    r += probeSH[base + 6u].rgb * (0.315392f * (3.0f * n.z * n.z - 1.0f));
    r += probeSH[base + 7u].rgb * (1.092548f * n.x * n.z);
    r += probeSH[base + 8u].rgb * (0.546274f * (n.x * n.x - n.y * n.y));
    return max(r, 0.0f);
}

static inline float3 v2_sample_probe_grid(constant ProdV2ProbeGrid& grid,
                                          constant float4* probeSH,
                                          float3 worldPos, float3 n) {
    const float3 biased = worldPos + n * grid.originAndBias.w;
    const float3 gp = (biased - grid.originAndBias.xyz) / max(grid.spacingAndPad.xyz, float3(1e-4f));
    const float3 maxIdx = float3(max(int(grid.counts.x) - 1, 0),
                                 max(int(grid.counts.y) - 1, 0),
                                 max(int(grid.counts.z) - 1, 0));
    const float3 clamped = clamp(gp, float3(0.0f), maxIdx);
    const uint3 p0 = uint3(floor(clamped));
    const uint3 p1 = min(p0 + 1u, uint3(maxIdx));
    const float3 t = clamped - float3(p0);

    float3 accum = 0.0f;
    float wSum = 0.0f;
    for (uint dz = 0u; dz < 2u; ++dz) {
        const uint z = dz == 0u ? p0.z : p1.z;
        const float wz = dz == 0u ? (1.0f - t.z) : t.z;
        for (uint dy = 0u; dy < 2u; ++dy) {
            const uint y = dy == 0u ? p0.y : p1.y;
            const float wy = dy == 0u ? (1.0f - t.y) : t.y;
            for (uint dx = 0u; dx < 2u; ++dx) {
                const uint x = dx == 0u ? p0.x : p1.x;
                const float wx = dx == 0u ? (1.0f - t.x) : t.x;
                const float3 probePos = grid.originAndBias.xyz + float3(x, y, z) * grid.spacingAndPad.xyz;
                const float3 toProbe = probePos - biased;
                const float dist = length(toProbe);
                const float vis = dist > 1e-4f ? max(0.05f, (dot(n, toProbe / dist) + 1.0f) * 0.5f) : 1.0f;
                const float w = wx * wy * wz * vis;
                const uint idx = (z * grid.counts.y + y) * grid.counts.x + x;
                accum += v2_eval_sh_probe(probeSH, idx, n) * w;
                wSum += w;
            }
        }
    }
    return wSum > 1e-6f ? accum / wSum : 0.0f;
}

static inline uint v2_cluster_index(constant ProdV2ClusterParams& p, float2 fragXY, float viewDepth) {
    const float u = clamp(fragXY.x / max(float(p.viewportWidth), 1.0f), 0.0f, 0.999999f);
    const float v = clamp(1.0f - fragXY.y / max(float(p.viewportHeight), 1.0f), 0.0f, 0.999999f);
    const uint cx = min(uint(u * float(p.clustersX)), p.clustersX - 1u);
    const uint cy = min(uint(v * float(p.clustersY)), p.clustersY - 1u);
    const float clampedDepth = clamp(viewDepth, p.nearMeters, p.farMeters);
    const float normZ = log(clampedDepth / p.nearMeters) * p.inverseLogRatio;
    const uint cz = min(uint(clamp(normZ, 0.0f, 0.999999f) * float(p.clustersZ)), p.clustersZ - 1u);
    return (cz * p.clustersY + cy) * p.clustersX + cx;
}

vertex ProdV2Varying production_v2_vertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant ProdV2Camera& camera [[buffer(0)]],
    constant ProdV2Vertex* vertices [[buffer(1)]],
    constant ProdV2Instance* instances [[buffer(2)]],
    constant uint* visibleIndices [[buffer(3)]],
    constant uint& batchBaseOffset [[buffer(4)]]) {
    const ProdV2Instance inst = instances[visibleIndices[batchBaseOffset + iid]];
    const ProdV2Vertex vtx = vertices[vid];

    const float4 worldPos = inst.model * float4(vtx.position.xyz, 1.0f);
    const float4 prevWorldPos = inst.previousModel * float4(vtx.position.xyz, 1.0f);
    const float3x3 normalMat = float3x3(inst.model[0].xyz, inst.model[1].xyz, inst.model[2].xyz);
    const float3 worldNormal = normalize(normalMat * vtx.normal.xyz);
    const float3 rawT = normalMat * vtx.tangent.xyz;
    const float3 worldTangent = length_squared(rawT) > 1e-8f ? normalize(rawT - worldNormal * dot(rawT, worldNormal)) : float3(1, 0, 0);
    const float4 viewPos = camera.view * worldPos;
    const float3x3 viewRot = float3x3(camera.view[0].xyz, camera.view[1].xyz, camera.view[2].xyz);

    ProdV2Varying out;
    out.currentClip = camera.viewProjection * worldPos;
    out.previousClip = camera.previousViewProjection * prevWorldPos;
    out.position = out.currentClip;
    out.worldPos = worldPos.xyz;
    out.worldNormal = worldNormal;
    out.worldTangent = float4(worldTangent, vtx.tangent.w < 0.0f ? -1.0f : 1.0f);
    out.viewPos = viewPos.xyz;
    out.viewNormal = normalize(viewRot * worldNormal);
    out.uv = vtx.uv.xy;
    out.tint = inst.tint.rgb;
    out.materialIndex = inst.metadata.x;
    return out;
}

fragment ProdV2Output production_v2_fragment(
    ProdV2Varying in [[stage_in]],
    constant ProdV2Camera& camera [[buffer(0)]],
    constant ProdV2Material* materials [[buffer(1)]],
    constant ProdV2Cascades& cascades [[buffer(2)]],
    constant ProdV2ProbeGrid& probeGrid [[buffer(3)]],
    constant float4* probeSH [[buffer(4)]],
    constant ProdV2ClusterParams& clusterParams [[buffer(5)]],
    constant ProdV2ClusterRange* clusterRanges [[buffer(6)]],
    constant ushort* clusterLightIndices [[buffer(7)]],
    constant ProdV2LocalLight* localLights [[buffer(8)]],
    texture2d<half, access::sample> brdfLUT [[texture(0)]],
    depth2d_array<float, access::sample> csmShadows [[texture(1)]],
    texturecube<half, access::sample> specCube [[texture(2)]],
    texture2d_array<half, access::sample> albedoArray [[texture(3)]],
    texture2d_array<half, access::sample> normalArray [[texture(4)]],
    texture2d_array<half, access::sample> ormArray [[texture(5)]],
    texture2d_array<half, access::sample> emissiveArray [[texture(6)]]) {
    constexpr sampler texSampler(filter::linear, mip_filter::linear, address::repeat, max_anisotropy(8));
    constexpr sampler clampSampler(filter::linear, mip_filter::linear, address::clamp_to_edge);

    const ProdV2Material mat = materials[in.materialIndex];
    const uint matFlags = as_type<uint>(mat.emissive.w);
    const bool isUnlit = (matFlags & 1u) != 0u;
    const bool hasClearcoat = (matFlags & 2u) != 0u;
    const bool isSkin = (matFlags & 4u) != 0u;
    const bool isWettable = (matFlags & 8u) != 0u;
    const bool isGlazing = (matFlags & 16u) != 0u;
    const bool isWater = (matFlags & 32u) != 0u;

    float3 albedo = mat.baseColor.rgb;
    if (mat.textureIndices.x >= 0) {
        albedo *= float3(albedoArray.sample(texSampler, in.uv, uint(mat.textureIndices.x)).rgb);
    }
    albedo = max(albedo * in.tint, 0.0f);

    float3 emissive = max(mat.emissive.rgb, 0.0f);
    if (mat.textureIndices.w >= 0) {
        emissive += float3(emissiveArray.sample(texSampler, in.uv, uint(mat.textureIndices.w)).rgb);
    }

    // Screen-space velocity (shared by opaque, unlit sky vault, and glazing).
    float2 velocity = 0.0f;
    if (in.currentClip.w > 1e-5f && in.previousClip.w > 1e-5f) {
        const float2 currNDC = in.currentClip.xy / in.currentClip.w;
        const float2 prevNDC = in.previousClip.xy / in.previousClip.w;
        const float2 currPx = float2((currNDC.x * 0.5f + 0.5f) * camera.eyeWorld.w,
                                     (0.5f - currNDC.y * 0.5f) * camera.viewportAndFlags.x);
        const float2 prevPx = float2((prevNDC.x * 0.5f + 0.5f) * camera.eyeWorld.w,
                                     (0.5f - prevNDC.y * 0.5f) * camera.viewportAndFlags.x);
        const float2 delta = prevPx - currPx;
        if (all(isfinite(delta)) && all(abs(delta) < 65500.0f)) {
            velocity = delta;
        }
    }

    if (isUnlit) {
        ProdV2Output skyOut;
        skyOut.color = float4(max(albedo + emissive, 0.0f), 1.0f);
        skyOut.velocity = half2(velocity);
        skyOut.ssrMask = 0.0h;
        return skyOut;
    }

    float ao = clamp(mat.pbr.z, 0.0f, 1.0f);
    float roughness = clamp(mat.pbr.y, 0.04f, 1.0f);
    float metallic = clamp(mat.pbr.x, 0.0f, 1.0f);
    if (mat.textureIndices.z >= 0) {
        const float3 orm = float3(ormArray.sample(texSampler, in.uv, uint(mat.textureIndices.z)).rgb);
        ao *= orm.r;
        roughness = clamp(roughness * orm.g, 0.04f, 1.0f);
        metallic = clamp(metallic * orm.b, 0.0f, 1.0f);
    }

    const float wetness = isWettable ? clamp(camera.skyHorizon.w, 0.0f, 1.0f) : 0.0f;
    if (wetness > 0.0f) {
        // Porous outdoor surfaces darken and form a thin glossy film when wet.
        albedo *= mix(1.0f, 0.54f, wetness);
        roughness = mix(roughness, 0.09f, wetness * 0.85f);
    }

    float3 nW = normalize(in.worldNormal);
    const float3 nGeomW = nW;
    if (mat.textureIndices.y >= 0) {
        const float3 sampled = float3(normalArray.sample(texSampler, in.uv, uint(mat.textureIndices.y)).rgb) * 2.0f - 1.0f;
        const float normalScale = mat.pbr.w > 0.0f ? mat.pbr.w : 1.0f;
        const float3 t = normalize(in.worldTangent.xyz);
        const float3 b = cross(nW, t) * in.worldTangent.w;
        const float3 ts = float3(sampled.xy * normalScale, max(sampled.z, 0.001f));
        nW = normalize(t * ts.x + b * ts.y + nW * ts.z);
    }

    const float3 vW = normalize(camera.eyeWorld.xyz - in.worldPos);
    // Double-sided foliage, glass and thin cloth face the viewer cleanly.
    if (dot(nW, vW) < 0.0f) { nW = -nW; }
    const float3x3 viewRot = float3x3(camera.view[0].xyz, camera.view[1].xyz, camera.view[2].xyz);
    const float3 nV = normalize(viewRot * nW);
    const float3 vV = normalize(-in.viewPos);
    const float viewDepth = max(-in.viewPos.z, clusterParams.nearMeters);
    const float3 sunDirW = normalize(camera.sunDirection.xyz);
    const float sunNDotL = dot(nW, sunDirW);
    const float maxMip = float(max(int(specCube.get_num_mip_levels()) - 1, 0));

    // 1. Directional key light with 4-cascade CSM PCF 3x3 shadows & slope bias.
    float3 color = 0.0f;
    float sunShadow = 1.0f;
    if (camera.sunColorIntensity.w > 0.0f) {
        sunShadow = camera.viewportAndFlags.y > 0.5f
            ? v2_eval_csm(csmShadows, cascades, in.worldPos, viewDepth, camera.sunDirection.w, sunNDotL)
            : 1.0f;
        const float3 sunRad = camera.sunColorIntensity.rgb * (camera.sunColorIntensity.w * sunShadow);
        color += v2_direct_pbr(nW, vW, sunDirW, albedo, metallic, roughness, sunRad);
        if (isSkin) {
            // Pre-integrated warm dermis terminator wrap approximation.
            const float wrap = clamp((sunNDotL + 0.42f) / 1.42f, 0.0f, 1.0f);
            const float scatter = max(wrap - max(sunNDotL, 0.0f), 0.0f);
            color += albedo * float3(1.0f, 0.42f, 0.24f) * sunRad * (scatter * 0.48f);
        }
    }

    // 2. Clustered dynamic local lights (up to 1,024 per view).
    if (clusterParams.clustersX > 0u) {
        const uint cid = v2_cluster_index(clusterParams, in.position.xy, viewDepth);
        const ProdV2ClusterRange range = clusterRanges[cid];
        for (uint i = 0u; i < range.count; ++i) {
            const ProdV2LocalLight light = localLights[clusterLightIndices[range.offset + i]];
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
                const float3 lRad = light.colorAndIntensity.rgb * (light.colorAndIntensity.w * atten);
                color += v2_direct_pbr(nV, vV, lV, albedo, metallic, roughness, lRad);
                if (isSkin) {
                    const float ln = dot(nV, lV);
                    const float wrap = clamp((ln + 0.38f) / 1.38f, 0.0f, 1.0f);
                    color += albedo * float3(1.0f, 0.40f, 0.22f) * lRad * (max(wrap - max(ln, 0.0f), 0.0f) * 0.35f);
                }
            }
        }
    }

    // 3. Localized L2 SH Irradiance Probe Grid GI + split-sum IBL specular.
    const float iblIntensity = camera.skyZenith.w;
    float alpha = 1.0f;
    if (iblIntensity > 0.0f) {
        const float nDotV = clamp(dot(nW, vW), 0.0f, 1.0f);
        const float3 f0 = mix(float3(0.04f), albedo, metallic);
        const float3 f = v2_fresnel_schlick_roughness(nDotV, f0, roughness);
        const float3 kd = (1.0f - f) * (1.0f - metallic);

        const float3 diffuseEnv = (camera.viewportAndFlags.z > 0.5f && probeGrid.counts.w > 0u)
            ? v2_sample_probe_grid(probeGrid, probeSH, in.worldPos, nW)
            : mix(camera.skyHorizon.rgb, camera.skyZenith.rgb, nW.y * 0.5f + 0.5f);

        const float3 rW = reflect(-vW, nW);
        const float3 prefiltered = camera.viewportAndFlags.w > 0.5f
            ? float3(specCube.sample(clampSampler, rW, level(roughness * maxMip)).rgb)
            : mix(camera.skyHorizon.rgb, camera.skyZenith.rgb, rW.y * 0.5f + 0.5f);

        const float2 brdf = float2(brdfLUT.sample(clampSampler, float2(nDotV, roughness)).rg);
        color += (kd * albedo * diffuseEnv + prefiltered * (f * brdf.x + brdf.y)) * (iblIntensity * ao);

        // Dielectric clearcoat layer (car paint, water, varnished walnut, glass).
        if (hasClearcoat || wetness > 0.15f) {
            const float coatWeight = hasClearcoat ? 1.0f : wetness * 0.65f;
            const float coatRough = isWater ? 0.06f : (hasClearcoat ? 0.09f : 0.12f);
            const float3 cn = isWater ? nW : normalize(mix(nW, dot(nGeomW, vW) < 0.0f ? -nGeomW : nGeomW, 0.35f));
            const float cNDotV = clamp(dot(cn, vW), 0.0f, 1.0f);
            const float3 cf = v2_fresnel_schlick(cNDotV, float3(0.04f));
            const float3 cr = reflect(-vW, cn);
            const float3 coatEnv = camera.viewportAndFlags.w > 0.5f
                ? float3(specCube.sample(clampSampler, cr, level(coatRough * maxMip)).rgb)
                : mix(camera.skyHorizon.rgb, camera.skyZenith.rgb, cr.y * 0.5f + 0.5f);
            color = mix(color, coatEnv * iblIntensity, cf.x * coatWeight * (isWater ? 0.92f : 0.72f));
            // Crisp sun glint on clearcoat.
            const float3 hW = normalize(vW + sunDirW);
            const float cNDotH = max(dot(cn, hW), 0.0f);
            const float cSpec = v2_ggx_ndf(cNDotH, coatRough) * 0.25f * coatWeight;
            color += camera.sunColorIntensity.rgb * (camera.sunColorIntensity.w * sunShadow * cf.x * min(cSpec, 8.0f));
        }

        if (isGlazing) {
            const float fresnel = clamp(v2_fresnel_schlick(nDotV, float3(0.04f)).x, 0.0f, 1.0f);
            alpha = mix(0.20f, 0.88f, fresnel);
        } else if (isWater) {
            const float fresnel = clamp(v2_fresnel_schlick(nDotV, float3(0.02f)).x, 0.0f, 1.0f);
            alpha = mix(0.76f, 0.96f, fresnel);
        }
    }

    color += emissive;

    // Roughness- and material-aware SSR mask so matte rugs/concrete/plaster/ceilings
    // stay naturally matte while water, glass, wet stone, metals, and clearcoat reflect.
    float ssrWeight = 0.0f;
    if (isWater) {
        ssrWeight = 0.88f;
    } else if (isGlazing) {
        ssrWeight = 0.78f;
    } else if (!isSkin) {
        const float smoothFactor = clamp((0.40f - roughness) / 0.32f, 0.0f, 1.0f);
        ssrWeight = smoothFactor * (0.28f + 0.65f * metallic);
        if (hasClearcoat) {
            ssrWeight = max(ssrWeight, 0.42f + 0.42f * metallic);
        }
        if (wetness > 0.05f) {
            ssrWeight = max(ssrWeight, wetness * 0.62f);
        }
    }

    ProdV2Output out;
    out.color = float4(max(color, 0.0f), alpha);
    out.velocity = half2(velocity);
    out.ssrMask = half(clamp(ssrWeight, 0.0f, 1.0f));
    return out;
}

vertex float4 production_v2_shadow_vertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant float4x4& lightViewProjection [[buffer(0)]],
    constant ProdV2Vertex* vertices [[buffer(1)]],
    constant ProdV2Instance* instances [[buffer(2)]],
    constant uint* visibleIndices [[buffer(3)]],
    constant uint& batchBaseOffset [[buffer(4)]]) {
    const ProdV2Instance inst = instances[visibleIndices[batchBaseOffset + iid]];
    return lightViewProjection * (inst.model * float4(vertices[vid].position.xyz, 1.0f));
}
