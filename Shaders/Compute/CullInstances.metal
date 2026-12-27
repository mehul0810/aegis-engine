#include <metal_stdlib>
using namespace metal;

struct AegisFrustumPlanes {
    float4 left;
    float4 right;
    float4 bottom;
    float4 top;
    float4 nearPlane;
    float4 farPlane;
    float4 leftScale, rightScale, bottomScale, topScale, nearScale, farScale;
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

// Preserve the original row magnitudes even when projection planes
// nearly cancel. Match GPUCullPlan's conservative input error allowance.
static inline bool aegis_inside_plane(float4 plane, float4 scale, float4 p, float4 extent, float radius) {
    const float margin = max(1.0f, dot(scale, extent)) * 0x1p-19f;
    return !(dot(plane, p) < -radius - margin);
}

static inline bool aegis_sphere_in_frustum(constant AegisFrustumPlanes& f, float3 center, float radius) {
    if (any((as_type<uint4>(float4(center, radius)) & 0x7f800000u) == 0x7f800000u) || radius < 0.0f)
        return false;
    const float4 p = float4(center, 1.0f);
    const float4 extent = float4(abs(center) + radius, 1.0f);
    return aegis_inside_plane(f.left, f.leftScale, p, extent, radius)
        && aegis_inside_plane(f.right, f.rightScale, p, extent, radius)
        && aegis_inside_plane(f.bottom, f.bottomScale, p, extent, radius)
        && aegis_inside_plane(f.top, f.topScale, p, extent, radius)
        && aegis_inside_plane(f.nearPlane, f.nearScale, p, extent, radius)
        && aegis_inside_plane(f.farPlane, f.farScale, p, extent, radius);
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
kernel void aegis_cull_instances_v2(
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

// Bound the projection of the sphere's enclosing box. Interval division
// includes both signs of X/Y and applies to rotated and off-axis views.
// Near-plane or eye crossings and uncertain arithmetic keep the instance.
static inline bool aegis_fully_behind_depth(constant AegisHiZCullParams& hiz,
                                            texture2d<float, access::read> pyramid,
                                            float3 center, float radius) {
    const float4x4 m = hiz.viewProjection;
    const float4 c = m * float4(center, 1.0f);
    float4 extent = float4(0.0f);
    float4 magnitude = abs(m[3]);
    for (uint axis = 0; axis < 3; ++axis) {
        extent += abs(m[axis]) * radius;
        magnitude += abs(m[axis]) * abs(center[axis]);
    }
    const float4 error = max(magnitude + extent, 1.0f) * 0x1p-19f;
    const float4 lo = c - extent - error;
    const float4 hi = c + extent + error;
    if (!all(isfinite(lo)) || !all(isfinite(hi)) || lo.w <= 0.0f || lo.z <= 0.0f) return false;

    const float2 low = min(lo.xy / lo.w, lo.xy / hi.w);
    const float2 high = max(hi.xy / lo.w, hi.xy / hi.w);
    if (!all(isfinite(low)) || !all(isfinite(high))) return false;
    const float2 first = float2(low.x, -high.y);
    const float2 last = float2(high.x, -low.y);
    if (any(first > 1.0f) || any(last < -1.0f)) return false;
    // Round out by half a pixel before integer addressing. Each reduction
    // covers 2*i and 2*i+1, with the odd trailing pixel on the final cell.
    const float2 size = hiz.viewportSize;
    const uint2 p0 = uint2(clamp((first * 0.5f + 0.5f) * size - 0.5f, 0.0f, size - 1.0f));
    const uint2 p1 = uint2(clamp((last * 0.5f + 0.5f) * size + 0.5f, 0.0f, size - 1.0f));
    const uint span = max(p1.x - p0.x, p1.y - p0.y);
    const uint level = min(hiz.maxMipLevel, span == 0u ? 0u : 32u - clz(span));
    const uint2 end = uint2(pyramid.get_width(level), pyramid.get_height(level)) - 1u;
    const uint2 a = min(p0 >> level, end);
    const uint2 b = min(p1 >> level, end);
    if (any(b - a > 1u)) return false;

    // A footprint can straddle a mip edge on either axis. Test the furthest
    // depth in all covered cells, at most four. Only [0,1) may hide geometry.
    float depth = 0.0f;
    for (uint y = a.y; y <= b.y; ++y) {
        for (uint x = a.x; x <= b.x; ++x) {
            const float d = pyramid.read(uint2(x, y), level).r;
            if (as_type<uint>(d) >= 0x3f800000u) return false;
            depth = max(depth, d);
        }
    }

    // Every point must satisfy z > (depth + bias) * w. Minimize that
    // single plane over the box to preserve the correlation between z
    // and w instead of guessing a nearest depth from a projection column.
    const float limit = depth + 1e-4f;
    float nearest = c.z - limit * c.w;
    for (uint axis = 0; axis < 3; ++axis)
        nearest -= radius * abs(m[axis].z - limit * m[axis].w);
    return limit < 1.0f && nearest > error.z + limit * error.w;
}

/// The versioned entry point prevents legacy center-tap kernels from
/// being selected when the application supplies a precompiled library.
kernel void aegis_cull_instances_hiz_v2(
    constant AegisCullParams& params [[buffer(0)]],
    constant AegisFrustumPlanes& frustum [[buffer(1)]],
    constant AegisHiZCullParams& hiz [[buffer(2)]],
    constant AegisInstanceBound* bounds [[buffer(3)]],
    constant uint* batchBaseOffsets [[buffer(4)]],
    constant uint* batchCapacities [[buffer(5)]],
    device uint* visibleIndices [[buffer(6)]],
    device atomic_uint* batchCounts [[buffer(7)]],
    texture2d<float, access::read> hiZPyramid [[texture(0)]],
    uint tid [[thread_position_in_grid]]) {
    if (tid >= params.instanceCount) return;
    const AegisInstanceBound b = bounds[tid];
    if (b.batchIndex >= params.batchCount) return;
    if ((b.lodMask & params.activeLODMask) == 0u) return;
    const float3 center = b.centerAndRadius.xyz;
    const float radius = b.centerAndRadius.w;
    if (!aegis_sphere_in_frustum(frustum, center, radius)) return;

    if (aegis_fully_behind_depth(hiz, hiZPyramid, center, radius)) return;

    const uint capacity = batchCapacities[b.batchIndex];
    const uint baseOffset = batchBaseOffsets[b.batchIndex];
    const uint localSlot = atomic_fetch_add_explicit(&batchCounts[b.batchIndex], 1u, memory_order_relaxed);
    if (localSlot >= capacity) return;
    const uint writeIndex = baseOffset + localSlot;
    if (writeIndex < params.instanceCount) {
        visibleIndices[writeIndex] = tid;
    }
}
