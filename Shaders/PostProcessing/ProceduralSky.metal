#include <metal_stdlib>
using namespace metal;
struct SkyUniforms {
    float4 forward;
    float4 right;
    float4 up;
    float4 zenith;
    float4 horizon;
    float4 ground;
    float4 sun;
    float4 sunColor;
};
vertex float4 proceduralSkyVertex(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0.0, 1.0);
}
fragment half4 proceduralSkyFragment(float4 position [[position]],
                                    constant SkyUniforms &u [[buffer(0)]]) {
    float2 uv = position.xy / float2(u.forward.w, u.right.w);
    float2 ndc = float2(2 * uv.x - 1, 1 - 2 * uv.y);
    float3 ray = normalize(u.forward.xyz + u.right.xyz * (ndc.x * u.up.w)
                                          + u.up.xyz * (ndc.y * u.zenith.w));
    float altitude = clamp(ray.y, -1.0, 1.0);
    float3 sky = altitude >= 0 ? mix(u.horizon.xyz, u.zenith.xyz, sqrt(altitude))
                               : mix(u.horizon.xyz, u.ground.xyz, sqrt(-altitude));
    float disc = smoothstep(u.sun.w, min(1.0, u.sun.w + 0.0002), dot(ray, u.sun.xyz));
    return half4(half3(min(sky + disc * u.sunColor.xyz, float3(65504))), 1);
}
