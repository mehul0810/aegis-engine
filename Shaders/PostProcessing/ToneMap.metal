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

// Uniform samples on a bounded grid. Output is scene-linear Rec.709 luminance.
static uint meter_hash(uint value) {
    value = (value ^ (value >> 16)) * 0x7feb352du;
    value = (value ^ (value >> 15)) * 0x846ca68bu;
    return value ^ (value >> 16);
}

kernel void hdr_luminance_samples(texture2d<float, access::read> radiance [[texture(0)]],
                                  device float* readings [[buffer(0)]],
                                  constant uint4& settings [[buffer(1)]],
                                  uint2 id [[thread_position_in_grid]]) {
    const uint2 grid = settings.xy;
    if (any(id >= grid)) return;
    const uint2 size(radiance.get_width(), radiance.get_height());
    uint2 coordinate = ((2u * id + 1u) * size) / (2u * grid);
    if (settings.z != 0u) {
        const uint hash = meter_hash(id.y * grid.x + id.x + 1u);
        const uint2 offset = uint2(hash & 3u, (hash >> 8) & 3u) * 2u + 1u;
        coordinate = ((8u * id + offset) * size) / (8u * grid);
    }
    const float3 rgb = radiance.read(coordinate).rgb;
    readings[id.y * grid.x + id.x] = all(isfinite(rgb))
        ? dot(max(rgb, float3(0.0f)), float3(0.2126f, 0.7152f, 0.0722f))
        : -1.0f;
}

// Linear Rec.709 display transform. Preserve midtones, then compress the
// brightest channel with continuous first derivative. No sRGB encoding here.
fragment float4 tone_map_display(float4 position [[position]],
                                 texture2d<float, access::read> radiance [[texture(0)]],
                                 constant float& exposure [[buffer(0)]],
                                 constant float& headroom [[buffer(1)]]) {
    float3 raw = radiance.read(uint2(position.xy)).rgb;
    float3 rgb = max(select(float3(0), raw, isfinite(raw)), 0.0f) * exposure;
    float peak = max(rgb.x, max(rgb.y, rgb.z));
    float knee = 0.60f * headroom;
    if (peak <= knee) return float4(rgb, 1);
    float span = headroom - knee;
    float compressed = headroom - span * span / (peak - knee + span);
    float3 scaled = rgb * (compressed / peak);
    float bleach = 1.0f - 1.0f / (1.0f + 0.12f * (peak - compressed) / headroom);
    // Round to the attachment precision explicitly before the store.
    float3 result = min(mix(scaled, float3(compressed), bleach), headroom);
    return float4(float3(half3(result)), 1);
}
