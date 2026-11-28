#include <metal_stdlib>
using namespace metal;

vertex float4 tone_map_vertex(uint id [[vertex_id]]) {
    constexpr float2 triangle[] = {float2(-1,-1), float2(3,-1), float2(-1,3)};
    return float4(triangle[id], 0, 1);
}

fragment float4 tone_map_fragment(float4 position [[position]],
                                  texture2d<float, access::read> radiance [[texture(0)]]) {
    float3 light = max(radiance.read(uint2(position.xy)).rgb, 0.0f);
    // Reinhard reference curve. The sRGB attachment handles the transfer function.
    return float4(light / (1.0f + light), 1.0f);
}
