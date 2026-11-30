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

// Independent implementation of the Khronos PBR Neutral specification.
fragment float4 tone_map_pbr_neutral(float4 position [[position]],
                                    texture2d<float, access::read> radiance [[texture(0)]],
                                    constant float& exposure [[buffer(0)]]) {
    const float3 sample = radiance.read(uint2(position.xy)).rgb;
    const float3 finiteSample = select(float3(0.0f), sample, isfinite(sample));
    const float3 exposed = max(finiteSample, float3(0.0f)) * exposure;

    constexpr float reflectance = 0.04f;
    constexpr float knee = 0.8f - reflectance;
    const float minimum = min(exposed.r, min(exposed.g, exposed.b));
    const float offset = minimum <= 2.0f * reflectance
        ? minimum * (1.0f - minimum / (4.0f * reflectance))
        : reflectance;
    const float3 adjusted = exposed - offset;
    const float peak = max(adjusted.r, max(adjusted.g, adjusted.b));
    if (peak <= knee) return float4(adjusted, 1.0f);

    constexpr float shoulder = 1.0f - knee;
    const float compressed = 1.0f - (shoulder * shoulder) / (peak - knee + shoulder);
    const float saturation = 1.0f / (1.0f + 0.15f * (peak - compressed));
    return float4(mix(float3(compressed), adjusted * (compressed / peak), saturation), 1.0f);
}
