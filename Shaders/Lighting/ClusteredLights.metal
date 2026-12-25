#include <metal_stdlib>
using namespace metal;

struct AegisClusterGridParams {
    uint clustersX;
    uint clustersY;
    uint clustersZ;
    uint reserved;
    float nearMeters;
    float farMeters;
    float inverseLogRatio;
    float pad;
};

struct AegisClusterRange {
    uint offset;
    uint count;
};

struct AegisClusteredLight {
    float4 positionAndRange;   // xyz = view-space position, w = range meters
    float4 colorAndIntensity;  // rgb = linear color, w = intensity
    float4 directionAndOuter;  // xyz = spot dir, w = outer cosine (-1 for point)
    float4 innerAndReserved;   // x = inner cosine
};

static inline uint aegis_cluster_index(constant AegisClusterGridParams& p,
                                       float2 screenUV, float viewDepth) {
    const uint cx = min(uint(max(screenUV.x, 0.0f) * float(p.clustersX)), p.clustersX - 1u);
    const uint cy = min(uint(max(screenUV.y, 0.0f) * float(p.clustersY)), p.clustersY - 1u);
    const float clampedDepth = clamp(viewDepth, p.nearMeters, p.farMeters);
    const float normZ = log(clampedDepth / p.nearMeters) * p.inverseLogRatio;
    const uint cz = min(uint(clamp(normZ, 0.0f, 1.0f) * float(p.clustersZ)), p.clustersZ - 1u);
    return (cz * p.clustersY + cy) * p.clustersX + cx;
}

/// Evaluates unshadowed direct radiance from all local lights assigned to the fragment's froxel.
[[maybe_unused]] static inline float3 aegis_eval_clustered_lights(
    constant AegisClusterGridParams& params,
    constant AegisClusterRange* ranges,
    constant ushort* lightIndices,
    constant AegisClusteredLight* lights,
    float2 screenUV,
    float viewDepth,
    float3 viewPos,
    float3 viewNormal,
    float3 albedo) {
    const uint clusterID = aegis_cluster_index(params, screenUV, viewDepth);
    const AegisClusterRange range = ranges[clusterID];
    float3 total = 0.0f;
    for (uint i = 0u; i < range.count; ++i) {
        const AegisClusteredLight light = lights[lightIndices[range.offset + i]];
        const float3 toLight = light.positionAndRange.xyz - viewPos;
        const float distSq = dot(toLight, toLight);
        const float rangeMeters = light.positionAndRange.w;
        const float rangeSq = rangeMeters * rangeMeters;
        if (distSq >= rangeSq || distSq <= 1e-8f) continue;

        const float dist = sqrt(distSq);
        const float3 l = toLight / dist;
        const float nDotL = max(dot(viewNormal, l), 0.0f);
        if (nDotL <= 0.0f) continue;

        // Smooth windowed inverse-square attenuation.
        const float ratio = distSq / rangeSq;
        const float window = max(1.0f - ratio * ratio, 0.0f);
        float atten = (window * window) / max(distSq, 1e-4f);

        // Optional spotlight cone.
        const float outerCos = light.directionAndOuter.w;
        if (outerCos > -1.0f) {
            const float innerCos = light.innerAndReserved.x;
            const float cosAngle = dot(-l, light.directionAndOuter.xyz);
            atten *= clamp((cosAngle - outerCos) / max(innerCos - outerCos, 1e-5f), 0.0f, 1.0f);
        }

        total += (albedo * (1.0f / 3.14159265358979323846f)) * light.colorAndIntensity.rgb
            * (light.colorAndIntensity.w * atten * nDotL);
    }
    return total;
}

/// Diagnostic compute probe verifying clustered shader compilation and froxel indexing.
kernel void aegis_clustered_light_count(
    constant AegisClusterGridParams& params [[buffer(0)]],
    constant AegisClusterRange* ranges [[buffer(1)]],
    device uint* outCounts [[buffer(2)]],
    uint2 tid [[thread_position_in_grid]]) {
    if (tid.x >= params.clustersX || tid.y >= params.clustersY) return;
    uint sum = 0u;
    for (uint z = 0u; z < params.clustersZ; ++z) {
        sum += ranges[(z * params.clustersY + tid.y) * params.clustersX + tid.x].count;
    }
    outCounts[tid.y * params.clustersX + tid.x] = sum;
}
