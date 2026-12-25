#include <metal_stdlib>
using namespace metal;

struct AegisFrustumPlanes {
    float4 left;
    float4 right;
    float4 bottom;
    float4 top;
    float4 nearPlane;
    float4 farPlane;
};

struct AegisInstanceBound {
    float4 centerAndRadius;
    uint batchIndex;
    uint lodMask;
    uint flags;
    uint reserved;
};

struct AegisDrawIndexedIndirectArgs {
    uint indexCount;
    uint instanceCount;
    uint indexStart;
    int  baseVertex;
    uint baseInstance;
};

struct AegisCullParams {
    uint instanceCount;
    uint batchCount;
    uint activeLODMask;
    uint reserved;
};

static inline bool aegis_sphere_in_frustum(constant AegisFrustumPlanes& f, float3 center, float radius) {
    if (!all(isfinite(center)) || !isfinite(radius) || radius < 0.0f) return false;
    const float4 p = float4(center, 1.0f);
    return dot(f.left, p) >= -radius
        && dot(f.right, p) >= -radius
        && dot(f.bottom, p) >= -radius
        && dot(f.top, p) >= -radius
        && dot(f.nearPlane, p) >= -radius
        && dot(f.farPlane, p) >= -radius;
}

/// GPU-driven frustum culling kernel matching `GPUCullPlan`.
/// Appends surviving instance indices into each batch's reserved range in `visibleIndices`
/// and atomically increments `indirectArgs[batchIndex].instanceCount`.
kernel void aegis_cull_instances(
    constant AegisCullParams& params [[buffer(0)]],
    constant AegisFrustumPlanes& frustum [[buffer(1)]],
    constant AegisInstanceBound* bounds [[buffer(2)]],
    constant uint* batchBaseOffsets [[buffer(3)]],
    device uint* visibleIndices [[buffer(4)]],
    device atomic_uint* batchCounts [[buffer(5)]],
    uint tid [[thread_position_in_grid]]) {
    if (tid >= params.instanceCount) return;
    const AegisInstanceBound b = bounds[tid];
    if (b.batchIndex >= params.batchCount) return;
    if ((b.lodMask & params.activeLODMask) == 0u) return;
    if (!aegis_sphere_in_frustum(frustum, b.centerAndRadius.xyz, b.centerAndRadius.w)) return;

    const uint localSlot = atomic_fetch_add_explicit(&batchCounts[b.batchIndex], 1u, memory_order_relaxed);
    const uint writeIndex = batchBaseOffsets[b.batchIndex] + localSlot;
    if (writeIndex < params.instanceCount) {
        visibleIndices[writeIndex] = tid;
    }
}
