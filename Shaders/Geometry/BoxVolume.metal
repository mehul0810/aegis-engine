#include <metal_stdlib>
using namespace metal;

kernel void BoxVolume(device float4 *out [[buffer(0)]], constant float4 *params [[buffer(1)]],
                      device const float4 *rays [[buffer(2)]], uint2 p [[thread_position_in_grid]]) {
    uint i = p.y * uint(params[0].w) + p.x;
    float4 ray = rays[i * 3], wall = rays[i * 3 + 1], pane = rays[i * 3 + 2];
    float nearT = 0, farT = ray.w;
    for (uint a = 0; a < 3; ++a) {
        float lo = params[1][a] - params[0][a], hi = params[2][a] - params[0][a];
        if (ray[a] == 0) {
            if (lo > 0 || hi < 0) farT = -1;
        } else {
            float2 extent = float2(lo, hi) / ray[a];
            nearT = max(nearT, min(extent.x, extent.y));
            farT = min(farT, max(extent.x, extent.y));
        }
    }
    float4 medium = params[3];
    float2 transmission = exp(-medium.w * max(float2(0), float2(farT, min(farT, wall.w)) - nearT));
    float3 opaque = mix(medium.xyz, wall.xyz, transmission.x);
    float3 film = mix(medium.xyz, pane.xyz, transmission.y);
    out[i] = float4(mix(opaque, film, wall.w < ray.w ? pane.w : 0.0f), 1);
}
