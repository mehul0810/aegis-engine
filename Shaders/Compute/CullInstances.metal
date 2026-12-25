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

/// Resets per-batch atomic counters and indirect instance counts before culling.
kernel void aegis_reset_cull_counts(
    constant AegisCullParams& params [[buffer(0)]],
    device uint* batchCounts [[buffer(1)]],
    device AegisDrawIndexedIndirectArgs* indirectArgs [[buffer(2)]],
    uint tid [[thread_position_in_grid]]) {
    if (tid >= params.batchCount) return;
    batchCounts[tid] = 0u;
    indirectArgs[tid].instanceCount = 0u;
}

/// GPU-driven frustum and LOD-mask culling kernel matching `GPUCullPlan`.
/// Enforces per-batch capacity bounds so surviving indices never overwrite neighboring batches.
kernel void aegis_cull_instances(
    constant AegisCullParams& params [[buffer(0)]],
    constant AegisFrustumPlanes& frustum [[buffer(1)]],
    constant AegisInstanceBound* bounds [[buffer(2)]],
    constant uint* batchBaseOffsets [[buffer(3)]],
    constant uint* batchCapacities [[buffer(4)]],
    device uint* visibleIndices [[buffer(5)]],
    device atomic_uint* batchCounts [[buffer(6)]],
    uint tid [[thread_position_in_grid]]) {
    if (tid >= params.instanceCount) return;
    const AegisInstanceBound b = bounds[tid];
    if (b.batchIndex >= params.batchCount) return;
    if ((b.lodMask & params.activeLODMask) == 0u) return;
    if (!aegis_sphere_in_frustum(frustum, b.centerAndRadius.xyz, b.centerAndRadius.w)) return;

    const uint capacity = batchCapacities[b.batchIndex];
    const uint baseOffset = batchBaseOffsets[b.batchIndex];
    const uint localSlot = atomic_fetch_add_explicit(&batchCounts[b.batchIndex], 1u, memory_order_relaxed);
    if (localSlot >= capacity) return;
    const uint writeIndex = baseOffset + localSlot;
    if (writeIndex < params.instanceCount) {
        visibleIndices[writeIndex] = tid;
    }
}

/// Clamps atomic batch counts to batch capacities and publishes final indirect draw arguments.
kernel void aegis_finalize_indirect_args(
    constant AegisCullParams& params [[buffer(0)]],
    constant uint* batchCapacities [[buffer(1)]],
    device const uint* batchCounts [[buffer(2)]],
    device AegisDrawIndexedIndirectArgs* indirectArgs [[buffer(3)]],
    uint tid [[thread_position_in_grid]]) {
    if (tid >= params.batchCount) return;
    const uint clamped = min(batchCounts[tid], batchCapacities[tid]);
    indirectArgs[tid].instanceCount = clamped;
}
