#include <metal_stdlib>
using namespace metal;

/// Copies a `depth32Float` render target into mip 0 of an `r32Float` Hi-Z pyramid.
kernel void aegis_hiz_copy_depth(
    depth2d<float, access::read> depthSource [[texture(0)]],
    texture2d<float, access::write> mip0 [[texture(1)]],
    uint2 tid [[thread_position_in_grid]]) {
    const uint2 size(mip0.get_width(), mip0.get_height());
    if (any(tid >= size)) return;
    const uint2 srcCoord = min(tid, uint2(depthSource.get_width() - 1, depthSource.get_height() - 1));
    // Poisoned depth must leave a hole all the way up the MAX pyramid.
    // Inspect bits before reduction so fast-math cannot assume finite input.
    const float depth = depthSource.read(srcCoord);
    const float safeDepth = as_type<uint>(depth) <= 0x3f800000u ? depth : 1.0f;
    mip0.write(float4(safeDepth, 0.0f, 0.0f, 1.0f), tid);
}

/// Conservative MAX-depth downsample for standard Metal [0, 1] depth (1.0 = farthest).
/// Handles odd dimensions by sampling an extra border texel so no occluder depth is ever dropped.
kernel void aegis_hiz_reduce_max(
    texture2d<float, access::read> srcMip [[texture(0)]],
    texture2d<float, access::write> dstMip [[texture(1)]],
    uint2 tid [[thread_position_in_grid]]) {
    const uint2 dstSize(dstMip.get_width(), dstMip.get_height());
    if (any(tid >= dstSize)) return;
    const uint2 srcSize(srcMip.get_width(), srcMip.get_height());
    const uint2 base = tid * 2u;

    float furthest = srcMip.read(min(base, srcSize - 1u)).r;
    furthest = max(furthest, srcMip.read(min(base + uint2(1u, 0u), srcSize - 1u)).r);
    furthest = max(furthest, srcMip.read(min(base + uint2(0u, 1u), srcSize - 1u)).r);
    furthest = max(furthest, srcMip.read(min(base + uint2(1u, 1u), srcSize - 1u)).r);

    // Extra conservative taps on odd dimensions.
    const bool oddX = (srcSize.x & 1u) != 0u;
    const bool oddY = (srcSize.y & 1u) != 0u;
    if (oddX) {
        furthest = max(furthest, srcMip.read(min(base + uint2(2u, 0u), srcSize - 1u)).r);
        furthest = max(furthest, srcMip.read(min(base + uint2(2u, 1u), srcSize - 1u)).r);
    }
    if (oddY) {
        furthest = max(furthest, srcMip.read(min(base + uint2(0u, 2u), srcSize - 1u)).r);
        furthest = max(furthest, srcMip.read(min(base + uint2(1u, 2u), srcSize - 1u)).r);
    }
    if (oddX && oddY) {
        furthest = max(furthest, srcMip.read(min(base + uint2(2u, 2u), srcSize - 1u)).r);
    }
    dstMip.write(float4(furthest, 0.0f, 0.0f, 1.0f), tid);
}
