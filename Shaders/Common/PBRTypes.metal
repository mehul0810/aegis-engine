#ifndef AEGIS_PBR_TYPES_H
#define AEGIS_PBR_TYPES_H

#include <metal_stdlib>
using namespace metal;

namespace aegis {

constant float kPi = 3.14159265358979323846f;
[[maybe_unused]] constant float kInvPi = 0.31830988618379067154f;

struct FrustumPlanes {
    float4 left;
    float4 right;
    float4 bottom;
    float4 top;
    float4 nearPlane;
    float4 farPlane;
};

struct InstanceBound {
    float4 centerAndRadius;
    uint batchIndex;
    uint lodMask;
    uint flags;
    uint reserved;
};

struct DrawIndexedIndirectArgs {
    uint indexCount;
    uint instanceCount;
    uint indexStart;
    int  baseVertex;
    uint baseInstance;
};

struct ClusterRange {
    uint offset;
    uint count;
};

struct LocalLightGPU {
    float4 positionAndRange;   // xyz = view-space position, w = range meters
    float4 colorAndIntensity;  // rgb = linear color, w = intensity
    float4 directionAndOuter;  // xyz = spot dir, w = outer cosine (-1 for point)
    float4 innerAndReserved;   // x = inner cosine
};

inline bool sphere_in_frustum(constant FrustumPlanes& f, float3 center, float radius) {
    if (!all(isfinite(center)) || !isfinite(radius) || radius < 0.0f) return false;
    const float4 p = float4(center, 1.0f);
    return dot(f.left, p) >= -radius
        && dot(f.right, p) >= -radius
        && dot(f.bottom, p) >= -radius
        && dot(f.top, p) >= -radius
        && dot(f.nearPlane, p) >= -radius
        && dot(f.farPlane, p) >= -radius;
}

inline float ggx_ndf(float nDotH, float alpha) {
    const float a2 = alpha * alpha;
    const float d = (nDotH * nDotH) * (a2 - 1.0f) + 1.0f;
    return a2 / max(kPi * d * d, 1e-7f);
}

inline float3 fresnel_schlick_roughness(float cosTheta, float3 f0, float roughness) {
    const float oneMinus = pow(clamp(1.0f - cosTheta, 0.0f, 1.0f), 5.0f);
    return f0 + (max(float3(1.0f - roughness), f0) - f0) * oneMinus;
}

} // namespace aegis

#endif
