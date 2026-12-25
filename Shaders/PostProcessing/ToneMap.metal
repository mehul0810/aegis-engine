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

// AgX filmic display transform (Troy Sobotka Rec.709 inset / log2 / 6th-order sigmoid / outset).
static float3 agx_default_contrast_approx(float3 x) {
    float3 x2 = x * x;
    float3 x4 = x2 * x2;
    return + 15.5f     * x4 * x2
           - 40.14f    * x4 * x
           + 31.96f    * x4
           - 6.868f    * x2 * x
           + 0.4298f   * x2
           + 0.1191f   * x
           - 0.00232f;
}

fragment float4 tone_map_agx(float4 position [[position]],
                             texture2d<float, access::read> radiance [[texture(0)]],
                             constant float& exposure [[buffer(0)]]) {
    constexpr float3x3 agxInset = float3x3(
        float3(0.842479062253094f,  0.0423282422610123f, 0.0423756549057051f),
        float3(0.0784335999999992f, 0.878468636469772f,  0.0784336f),
        float3(0.0792237451477643f, 0.0791661274605434f, 0.879142973793104f)
    );
    constexpr float3x3 agxOutset = float3x3(
        float3( 1.19687900512017f,   -0.0528968517574562f, -0.0529716355144438f),
        float3(-0.0980208811401368f,  1.15190312990417f,   -0.0980434501171241f),
        float3(-0.0990297440797205f, -0.0989611768448433f,  1.15107367264116f)
    );
    constexpr float minEV = -12.47393f;
    constexpr float maxEV = 4.026069f;

    const float3 sample = radiance.read(uint2(position.xy)).rgb;
    const float3 finiteSample = select(float3(0.0f), sample, isfinite(sample));
    float3 color = max(finiteSample, float3(0.0f)) * exposure;
    color = agxInset * color;
    color = max(color, float3(1e-10f));
    color = (log2(color) - minEV) / (maxEV - minEV);
    color = clamp(color, 0.0f, 1.0f);
    color = agx_default_contrast_approx(color);
    color = agxOutset * color;
    color = pow(max(color, float3(0.0f)), float3(2.2f));
    return float4(clamp(color, 0.0f, 1.0f), 1.0f);
}

// Soft-knee HDR bloom prefilter kernel. settings = (threshold, knee, intensity, reserved).
kernel void hdr_bloom_prefilter(texture2d<float, access::read> radiance [[texture(0)]],
                                texture2d<float, access::write> output [[texture(1)]],
                                constant float4& settings [[buffer(0)]],
                                uint2 id [[thread_position_in_grid]]) {
    const uint2 outSize(output.get_width(), output.get_height());
    if (any(id >= outSize)) return;
    const uint2 inSize(radiance.get_width(), radiance.get_height());
    const uint2 base = min(id * 2u, inSize - 1u);
    float3 avg = 0.0f;
    for (uint dy = 0u; dy < 2u; ++dy) {
        for (uint dx = 0u; dx < 2u; ++dx) {
            const uint2 coord = min(base + uint2(dx, dy), inSize - 1u);
            const float3 s = radiance.read(coord).rgb;
            avg += max(select(float3(0.0f), s, isfinite(s)), float3(0.0f));
        }
    }
    avg *= 0.25f;
    const float brightness = max(avg.r, max(avg.g, avg.b));
    const float threshold = settings.x;
    const float knee = max(settings.y, 1e-4f);
    float soft = clamp(brightness - threshold + knee, 0.0f, 2.0f * knee);
    soft = (soft * soft) / (4.0f * knee);
    const float contribution = max(soft, brightness - threshold) / max(brightness, 1e-5f);
    output.write(float4(avg * contribution * settings.z, 1.0f), id);
}

// Separable 9-tap Gaussian bloom blur kernel. direction = (1, 0) horizontal or (0, 1) vertical.
kernel void hdr_bloom_blur(texture2d<float, access::read> source [[texture(0)]],
                           texture2d<float, access::write> output [[texture(1)]],
                           constant int2& direction [[buffer(0)]],
                           uint2 id [[thread_position_in_grid]]) {
    const int2 size(output.get_width(), output.get_height());
    if (int(id.x) >= size.x || int(id.y) >= size.y) return;
    constexpr float weights[5] = { 0.2270270270f, 0.1945945946f, 0.1216216216f, 0.0540540541f, 0.0162162162f };
    const int2 origin = int2(id);
    float3 sum = source.read(uint2(origin)).rgb * weights[0];
    for (int i = 1; i < 5; ++i) {
        const int2 p0 = clamp(origin + direction * i, int2(0), size - 1);
        const int2 p1 = clamp(origin - direction * i, int2(0), size - 1);
        sum += (source.read(uint2(p0)).rgb + source.read(uint2(p1)).rgb) * weights[i];
    }
    output.write(float4(max(sum, float3(0.0f)), 1.0f), id);
}

// Additive bloom composite into scene-linear HDR buffer before display tone mapping.
kernel void hdr_bloom_composite(texture2d<float, access::read> sceneHDR [[texture(0)]],
                                texture2d<float, access::sample> bloom [[texture(1)]],
                                texture2d<float, access::write> output [[texture(2)]],
                                constant float& bloomStrength [[buffer(0)]],
                                uint2 id [[thread_position_in_grid]]) {
    const uint2 size(output.get_width(), output.get_height());
    if (any(id >= size)) return;
    constexpr sampler bilinear(filter::linear, address::clamp_to_edge);
    const float2 uv = (float2(id) + 0.5f) / float2(size);
    const float3 base = max(select(float3(0.0f), sceneHDR.read(id).rgb, isfinite(sceneHDR.read(id).rgb)), 0.0f);
    const float3 glow = max(bloom.sample(bilinear, uv).rgb, 0.0f);
    output.write(float4(base + glow * max(bloomStrength, 0.0f), 1.0f), id);
}

// Optional 3D LUT color grading fragment pass (tetrahedral-free trilinear lookup in [0,1] RGB).
fragment float4 tone_map_lut3d(float4 position [[position]],
                               texture2d<float, access::read> source [[texture(0)]],
                               texture3d<float, access::sample> lut [[texture(1)]],
                               constant float& blend [[buffer(0)]]) {
    constexpr sampler trilinear(filter::linear, address::clamp_to_edge);
    const float3 raw = clamp(source.read(uint2(position.xy)).rgb, 0.0f, 1.0f);
    const float lutSize = float(lut.get_width());
    const float3 scaled = raw * ((lutSize - 1.0f) / lutSize) + (0.5f / lutSize);
    const float3 graded = lut.sample(trilinear, scaled).rgb;
    return float4(mix(raw, graded, clamp(blend, 0.0f, 1.0f)), 1.0f);
}
