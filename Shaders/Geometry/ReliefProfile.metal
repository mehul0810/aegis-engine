#include <metal_stdlib>
using namespace metal;
kernel void ReliefProfile(device float4 *out [[buffer(0)]], constant float4 *v [[buffer(1)]],
                          uint2 p [[thread_position_in_grid]]) {
    uint i = p.y * uint(v[0].x) + p.x;
    float u = v[0].y + (float(p.x) + 0.5f) * v[0].z;
    uint mode = uint(v[0].w);
    constant float *h = (constant float *)(v + 2);
    float shear = v[1].x, x = u;
    bool displaced = mode == 2;
    float shadow = float(u >= (displaced ? -h[0] : 0.0f) && u < (displaced ? 8.0f - h[8] : 8.0f));
    out[i] = float4(-1, 0, shadow, 0);
    if (displaced) {
        for (uint j = 0; j < 8; ++j) {
            float a = float(j) + shear * h[j], b = float(j + 1) + shear * h[j+1];
            if (u < a || u >= b) continue;
            float t = (u - a) / (b - a);
            out[i] = float4(float(j) + t, h[j+1] - h[j], shadow, (shear - v[1].y) * mix(h[j],h[j+1],t));
            return;
        }
        return;
    }
    if (u < 0 || u >= 8) return;
    if (mode == 1) {
        uint j = uint(u);
        x = clamp(u - shear * mix(h[j], h[j+1], fract(u)), 0.0f, 8.0f);
    }
    uint j = min(7u, uint(x));
    out[i] = float4(x, h[j+1] - h[j], shadow, 0);
}
