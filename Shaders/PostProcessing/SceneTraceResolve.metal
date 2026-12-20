#include <metal_stdlib>
using namespace metal;

// The caller invalidates history on changes to the scene, lighting, target,
// origin or camera epoch. Positions in both frames share one local basis.
static float2 trace_pixel(float3 offset, float depth, float2 size, constant float4 *camera) {
    float2 plane = float2(dot(offset, camera[1].xyz), -dot(offset, camera[2].xyz));
    float2 tangent = float2(camera[1].w, camera[2].w);
    return (0.5f + 0.5f * plane / (depth * tangent)) * size - camera[4].xy;
}

kernel void scene_trace_resolve(texture2d<float, access::read> current [[texture(0)]],
                                texture2d<float, access::read> hits [[texture(1)]],
                                texture2d<float, access::read> previous [[texture(2)]],
                                texture2d<float, access::read> previousHits [[texture(3)]],
                                texture2d<float, access::write> resolved [[texture(4)]],
                                constant float4 *camera [[buffer(0)]],
                                uint2 pixel [[thread_position_in_grid]]) {
    uint2 extent(resolved.get_width(), resolved.get_height());
    if (any(pixel >= extent)) return;
    if (current.get_width() != extent.x || current.get_height() != extent.y) {
        resolved.write(float4(0, 0, 0, 1), pixel);
        return;
    }
    float3 now = current.read(pixel).rgb;
    float4 result = float4(all(isfinite(now)) ? now : float3(0), 1);
    // Every rejection returns the fresh sample with a new history count.
    do {
        if (!all(isfinite(now)) || camera[4].z != 1 || !all(isfinite(camera[4])) ||
            camera[4].w <= 1 || camera[4].w > 32 || camera[4].w != floor(camera[4].w) ||
            any(abs(camera[4].xy) > 0.5f) ||
            hits.get_width() != extent.x || hits.get_height() != extent.y ||
            previous.get_width() != extent.x || previous.get_height() != extent.y ||
            previousHits.get_width() != extent.x || previousHits.get_height() != extent.y) break;
        float4 hit = hits.read(pixel);
        if (!all(isfinite(hit)) || hit.w < 1 || hit.w != floor(hit.w)) break;
        float zNear = camera[0].w, zFar = camera[3].w;
        float3 offset = hit.xyz - camera[0].xyz;
        float z = dot(offset, camera[3].xyz);
        if (!(zNear > 0 && zFar > zNear && z >= zNear && z <= zFar &&
              camera[1].w > 0 && camera[2].w > 0)) break;
        float2 size = float2(extent);
        float2 target = trace_pixel(offset, z, size, camera);
        if (!all(isfinite(target)) || any(target < 0) || any(target >= size)) break;
        float2 center = floor(target) + 0.5f;
        // This resolve supports half-pixel jitter, unlike the narrower
        // sampleDecision diagnostic. Nearest lookup is within half a pixel.
        uint2 source = uint2(target);
        float4 priorHit = previousHits.read(source);
        if (!all(isfinite(priorHit)) || priorHit.w != hit.w) break;
        float3 priorOffset = priorHit.xyz - camera[0].xyz;
        float priorZ = dot(priorOffset, camera[3].xyz);
        if (!(priorZ >= zNear && priorZ <= zFar)) break;
        float2 priorPixel = trace_pixel(priorOffset, priorZ, size, camera);
        if (!all(isfinite(priorPixel)) || any(abs(priorPixel - center) > 0.125f)) break;
        // Check both camera depth and world-space separation. Allow 2.5
        // pixel widths at the closer hit to accommodate oblique surfaces.
        float width = 2.f * min(z, priorZ) * max(camera[1].w / size.x, camera[2].w / size.y);
        float separation = distance(hit.xyz, priorHit.xyz);
        if (!isfinite(width) || !isfinite(separation) || width <= 0 ||
            abs(z - priorZ) > 2.5f * width || separation > 2.5f * width) break;
        float4 old = previous.read(source);
        if (!all(isfinite(old)) || old.w < 1 || old.w > 32 || old.w != floor(old.w)) break;

        // A stationary ray can accumulate unbiased stochastic samples. For
        // reprojected rays, restrict history to the current triangle's range.
        float3 history = old.rgb;
        // Orbiting a mirror can preserve both the hit point and the pixel
        // while changing its reflected direction.
        bool moved = any(camera[5].xyz != camera[0].xyz);
        if (moved || any(source != pixel) || any(abs(priorPixel - target) > 0.001f)) {
            float3 low = now, high = now;
            for (int y = -1; y <= 1; ++y) {
                for (int x = -1; x <= 1; ++x) {
                    int2 q = int2(pixel) + int2(x,y);
                    if (any(q < 0) || any(q >= int2(extent))) continue;
                    if (hits.read(uint2(q)).w != hit.w) continue;
                    float3 rgb = current.read(uint2(q)).rgb;
                    if (!all(isfinite(rgb))) continue;
                    low = min(low, rgb);
                    high = max(high, rgb);
                }
            }
            // A small relative margin lets noisy indirect light survive
            // subpixel shifts without accepting an unrelated bright trail.
            float3 margin = (high - low) * 0.25f + max(now, 0.f) * 0.1f;
            history = clamp(history, low - margin, high + margin);
        }
        float count = min(old.w + 1, moved ? min(4.f, camera[4].w) : camera[4].w);
        result = float4(mix(history, now, 1.f / count), count);
    } while (false);
    resolved.write(result, pixel);
}
