#include <metal_stdlib>
using namespace metal;

struct AegisSSParams {
    float4x4 projection;
    float4x4 invProjection;
    float4 screenSize;       // xy = size, zw = invSize
    float4 sunDirAndFog;     // xyz = view-space toward sun (unit), w = fogExtinctionPerMeter
    float4 fogColorAndHeight;// rgb = linear fog color, w = heightFalloff
    float4 aoAndSSR;         // x = aoRadiusMeters, y = aoStrength, z = ssrStrength, w = ssrMaxDist
};

static inline float3 ss_reconstruct_view(float2 uv, float depth, constant float4x4& invProj) {
    const float4 ndc = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, depth, 1.0f);
    const float4 v = invProj * ndc;
    return v.xyz / max(v.w, 1e-6f);
}

static inline float3 ss_normal_from_depth(depth2d<float, access::read> depthTex,
                                          uint2 coord, uint2 size, constant float4x4& invProj) {
    const float2 invSize = 1.0f / float2(size);
    const float dC = depthTex.read(coord);
    const float dR = depthTex.read(min(coord + uint2(1u, 0u), size - 1u));
    const float dU = depthTex.read(min(coord + uint2(0u, 1u), size - 1u));
    const float3 pC = ss_reconstruct_view((float2(coord) + 0.5f) * invSize, dC, invProj);
    const float3 pR = ss_reconstruct_view((float2(min(coord + uint2(1u, 0u), size - 1u)) + 0.5f) * invSize, dR, invProj);
    const float3 pU = ss_reconstruct_view((float2(min(coord + uint2(0u, 1u), size - 1u)) + 0.5f) * invSize, dU, invProj);
    const float3 n = cross(pU - pC, pR - pC);
    return length_squared(n) > 1e-10f ? normalize(n) : float3(0.0f, 0.0f, 1.0f);
}

/// Horizon-based contact & ambient occlusion pass (GTAO-inspired bounded radial taps).
kernel void aegis_gtao_ao(
    constant AegisSSParams& params [[buffer(0)]],
    depth2d<float, access::read> depthTex [[texture(0)]],
    texture2d<half, access::write> aoOut [[texture(1)]],
    uint2 tid [[thread_position_in_grid]]) {
    const uint2 size(aoOut.get_width(), aoOut.get_height());
    if (any(tid >= size)) return;
    const float depth = depthTex.read(tid);
    if (depth >= 0.9999f) {
        aoOut.write(half4(1.0h), tid);
        return;
    }

    const float2 uv = (float2(tid) + 0.5f) * params.screenSize.zw;
    const float3 centerPos = ss_reconstruct_view(uv, depth, params.invProjection);
    const float3 n = ss_normal_from_depth(depthTex, tid, size, params.invProjection);
    const float radius = max(params.aoAndSSR.x, 0.1f);
    const float strength = clamp(params.aoAndSSR.y, 0.0f, 4.0f);

    constexpr float2 dirs[8] = {
        float2(1, 0), float2(-1, 0), float2(0, 1), float2(0, -1),
        float2(0.7071f, 0.7071f), float2(-0.7071f, 0.7071f),
        float2(0.7071f, -0.7071f), float2(-0.7071f, -0.7071f)
    };

    const float pxScale = clamp((radius * params.projection[1][1]) / max(-centerPos.z, 0.25f) * params.screenSize.y * 0.5f, 2.0f, 32.0f);
    float occ = 0.0f;
    for (uint i = 0u; i < 8u; ++i) {
        for (uint s = 1u; s <= 2u; ++s) {
            const float2 offset = dirs[i] * (pxScale * (float(s) * 0.5f));
            const int2 tapI = clamp(int2(tid) + int2(round(offset)), int2(0), int2(size) - 1);
            const uint2 tap = uint2(tapI);
            const float dTap = depthTex.read(tap);
            if (dTap >= 0.9999f) continue;
            const float3 pTap = ss_reconstruct_view((float2(tap) + 0.5f) * params.screenSize.zw, dTap, params.invProjection);
            const float3 delta = pTap - centerPos;
            const float dist = length(delta);
            if (dist < 1e-4f || dist > radius * 2.0f) continue;
            const float ndotd = max(dot(n, delta / dist) - 0.12f, 0.0f);
            const float falloff = 1.0f - clamp(dist / (radius * 2.0f), 0.0f, 1.0f);
            occ += ndotd * falloff;
        }
    }
    const float ao = clamp(1.0f - (occ / 16.0f) * strength, 0.0f, 1.0f);
    aoOut.write(half4(half(ao)), tid);
}

/// Screen-space reflection raymarcher for wet roads, glass, and smooth metallic surfaces.
kernel void aegis_ssr_trace(
    constant AegisSSParams& params [[buffer(0)]],
    texture2d<half, access::sample> sceneHDR [[texture(0)]],
    depth2d<float, access::read> depthTex [[texture(1)]],
    texture2d<half, access::read> ssrMaskTex [[texture(2)]],
    texture2d<half, access::write> ssrOut [[texture(3)]],
    uint2 tid [[thread_position_in_grid]]) {
    const uint2 size(ssrOut.get_width(), ssrOut.get_height());
    if (any(tid >= size)) return;
    const float depth = depthTex.read(tid);
    const float maskW = (tid.x < ssrMaskTex.get_width() && tid.y < ssrMaskTex.get_height())
        ? clamp(float(ssrMaskTex.read(tid).r), 0.0f, 1.0f)
        : 1.0f;
    const float strength = clamp(params.aoAndSSR.z, 0.0f, 1.0f) * maskW;
    if (depth >= 0.9999f || strength <= 0.01f) {
        ssrOut.write(half4(0.0h), tid);
        return;
    }

    const float2 uv = (float2(tid) + 0.5f) * params.screenSize.zw;
    const float3 origin = ss_reconstruct_view(uv, depth, params.invProjection);
    const float3 n = ss_normal_from_depth(depthTex, tid, size, params.invProjection);
    const float3 v = normalize(-origin);
    const float3 reflDir = reflect(-v, n);
    if (reflDir.z >= -0.01f) {
        ssrOut.write(half4(0.0h), tid);
        return;
    }

    const float maxDist = max(params.aoAndSSR.w, 1.0f);
    const uint steps = 24u;
    const float stepLen = maxDist / float(steps);
    constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);

    float3 hitColor = 0.0f;
    float hitAlpha = 0.0f;
    for (uint step = 1u; step <= steps; ++step) {
        const float3 p = origin + reflDir * (stepLen * float(step));
        const float4 clip = params.projection * float4(p, 1.0f);
        if (clip.w <= 1e-4f) break;
        const float3 ndc = clip.xyz / clip.w;
        const float2 rUV = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
        if (any(rUV < 0.0f) || any(rUV > 1.0f)) break;

        const uint2 rCoord = uint2(clamp(rUV * float2(size), 0.0f, float2(size - 1u)));
        const float sceneDepth = depthTex.read(rCoord);
        if (sceneDepth >= 0.9999f) continue;
        const float3 scenePos = ss_reconstruct_view(rUV, sceneDepth, params.invProjection);
        const float diff = scenePos.z - p.z;
        const float thickness = stepLen * 1.6f;
        if (diff >= 0.0f && diff < thickness) {
            const float edgeFade = min(min(rUV.x, 1.0f - rUV.x), min(rUV.y, 1.0f - rUV.y));
            const float distFade = 1.0f - (float(step) / float(steps)) * 0.5f;
            const float thickFade = 1.0f - (diff / thickness) * 0.5f;
            const float fresnel = pow(clamp(1.0f - max(dot(n, v), 0.0f), 0.0f, 1.0f), 3.0f);
            hitColor = float3(sceneHDR.sample(linearClamp, rUV).rgb);
            hitAlpha = clamp(edgeFade * 10.0f, 0.0f, 1.0f) * distFade * thickFade
                * clamp(0.18f + fresnel * 0.82f, 0.0f, 1.0f) * strength;
            break;
        }
    }
    ssrOut.write(half4(half3(hitColor), half(hitAlpha)), tid);
}

/// Applies AO, SSR, and exponential atmospheric fog + Mie sun scattering in one pass.
kernel void aegis_volumetric_fog_composite(
    constant AegisSSParams& params [[buffer(0)]],
    texture2d<half, access::read> sceneHDR [[texture(0)]],
    texture2d<half, access::read> aoTex [[texture(1)]],
    texture2d<half, access::read> ssrTex [[texture(2)]],
    depth2d<float, access::read> depthTex [[texture(3)]],
    texture2d<half, access::write> outputHDR [[texture(4)]],
    uint2 tid [[thread_position_in_grid]]) {
    const uint2 size(outputHDR.get_width(), outputHDR.get_height());
    if (any(tid >= size)) return;

    const float4 src = float4(sceneHDR.read(tid));
    const float ao = float(aoTex.read(tid).r);
    const float4 ssr = float4(ssrTex.read(tid));
    const float depth = depthTex.read(tid);

    float3 color = max(src.rgb * mix(1.0f, ao, 0.85f), 0.0f);
    color = mix(color, max(ssr.rgb, 0.0f), clamp(ssr.a, 0.0f, 1.0f));

    const float extinction = max(params.sunDirAndFog.w, 0.0f);
    if (extinction > 0.0f) {
        const float2 uv = (float2(tid) + 0.5f) * params.screenSize.zw;
        const float3 viewPos = ss_reconstruct_view(uv, min(depth, 0.9999f), params.invProjection);
        const float dist = length(viewPos);
        const float transmittance = exp(-dist * extinction);
        const float3 viewDir = dist > 1e-4f ? normalize(viewPos) : float3(0, 0, -1);
        const float cosTheta = max(dot(viewDir, normalize(params.sunDirAndFog.xyz)), 0.0f);
        const float mie = pow(cosTheta, 8.0f) * 0.45f;
        const float3 fogRadiance = max(params.fogColorAndHeight.rgb, 0.0f) * (1.0f + mie);
        color = mix(fogRadiance, color, transmittance);
    }

    outputHDR.write(half4(half3(max(color, 0.0f)), 1.0h), tid);
}
