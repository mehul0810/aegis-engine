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

struct AegisHiZCullParams {
    float4x4 viewProjection;
    float2 viewportSize;
    uint maxMipLevel;
    uint reserved;
};

/// GPU-driven frustum + LOD + conservative Hi-Z occlusion culling kernel.
/// Projects each surviving instance's bounding sphere to screen UV and nearest clip depth,
/// samples the corresponding `r32Float` MAX-depth mip, and culls strictly occluded instances.
kernel void aegis_cull_instances_hiz(
    constant AegisCullParams& params [[buffer(0)]],
    constant AegisFrustumPlanes& frustum [[buffer(1)]],
    constant AegisHiZCullParams& hiz [[buffer(2)]],
    constant AegisInstanceBound* bounds [[buffer(3)]],
    constant uint* batchBaseOffsets [[buffer(4)]],
    constant uint* batchCapacities [[buffer(5)]],
    device uint* visibleIndices [[buffer(6)]],
    device atomic_uint* batchCounts [[buffer(7)]],
    texture2d<float, access::sample> hiZPyramid [[texture(0)]],
    uint tid [[thread_position_in_grid]]) {
    if (tid >= params.instanceCount) return;
    const AegisInstanceBound b = bounds[tid];
    if (b.batchIndex >= params.batchCount) return;
    if ((b.lodMask & params.activeLODMask) == 0u) return;
    const float3 center = b.centerAndRadius.xyz;
    const float radius = b.centerAndRadius.w;
    if (!aegis_sphere_in_frustum(frustum, center, radius)) return;

    // Conservative Hi-Z sphere occlusion test (skip if crossing near plane or degenerate).
    const float4 clipCenter = hiz.viewProjection * float4(center, 1.0f);
    if (clipCenter.w > radius + 1e-4f) {
        const float2 ndc = clipCenter.xy / clipCenter.w;
        const float2 uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
        // Project radius conservatively to screen pixels using the sphere's nearest depth denominator.
        const float projScale = max(length(hiz.viewProjection[0].xy), length(hiz.viewProjection[1].xy));
        const float screenRadiusPx = (radius * projScale) / max(clipCenter.w - radius, 1e-3f) * max(hiz.viewportSize.x, hiz.viewportSize.y) * 0.5f;
        const float mipF = clamp(ceil(log2(max(screenRadiusPx * 2.0f, 1.0f))), 0.0f, float(hiz.maxMipLevel));
        constexpr sampler nearestClamp(filter::nearest, mip_filter::nearest, address::clamp_to_edge);
        const float occluderDepth = hiZPyramid.sample(nearestClamp, clamp(uv, 0.0f, 1.0f), level(mipF)).r;

        // Compute conservative nearest NDC Z of the sphere along view axis.
        const float nearestZ = (clipCenter.z - radius * length(hiz.viewProjection[2].xyz)) / max(clipCenter.w - radius, 1e-3f);
        if (nearestZ > occluderDepth + 1e-4f && occluderDepth < 1.0f) {
            return;
        }
    }

    const uint capacity = batchCapacities[b.batchIndex];
    const uint baseOffset = batchBaseOffsets[b.batchIndex];
    const uint localSlot = atomic_fetch_add_explicit(&batchCounts[b.batchIndex], 1u, memory_order_relaxed);
    if (localSlot >= capacity) return;
    const uint writeIndex = baseOffset + localSlot;
    if (writeIndex < params.instanceCount) {
        visibleIndices[writeIndex] = tid;
    }
}
