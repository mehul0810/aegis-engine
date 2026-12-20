#include <metal_stdlib>
using namespace metal;

// The caller invalidates history on changes to the scene, lighting, target,
// origin or camera epoch. Positions in both frames share one local basis.
static float2 trace_pixel(float3 offset, float depth, float2 size, constant float4 *camera) {
    float2 plane = float2(dot(offset, camera[1].xyz), -dot(offset, camera[2].xyz));
    float2 tangent = float2(camera[1].w, camera[2].w);
    return (0.5f + 0.5f * plane / (depth * tangent)) * size - camera[4].xy;
}

// Resolve half-way ties toward the parent input texel in the 2x2 block.
// Use the identical rule when locating the guide for a history texel.
static uint2 trace_anchor(uint2 pixel, float2 location, float2 size) {
    float2 parent = float2(pixel / 2u) + 0.5f;
    return uint2(clamp(select(floor(location), floor(parent), abs(location - parent) <= 0.5f),
                       float2(0), size - 1.f));
}

kernel void scene_trace_resolve(texture2d<float, access::read> current [[texture(0)]],
                                texture2d<float, access::read> hits [[texture(1)]],
                                texture2d<float, access::read> previous [[texture(2)]],
                                texture2d<float, access::read> previousHits [[texture(3)]],
                                texture2d<float, access::write> resolved [[texture(4)]],
                                texture2d<float, access::read> mirror [[texture(5)]],
                                texture2d<float, access::read> previousMirror [[texture(6)]],
                                constant float4 *camera [[buffer(0)]],
                                uint2 pixel [[thread_position_in_grid]]) {
    uint2 extent(resolved.get_width(), resolved.get_height());
    if (any(pixel >= extent)) return;
    uint2 inputSize(current.get_width(), current.get_height());
    bool upscale = all(extent == 2u * inputSize);
    float2 jitter = camera[6].xy;
    if ((!upscale && any(extent != inputSize)) || !all(isfinite(jitter)) ||
        any(abs(jitter) > 0.5f) || hits.get_width() != inputSize.x || hits.get_height() != inputSize.y) {
        resolved.write(float4(0, 0, 0, 1), pixel);
        return;
    }

    // Output centers are fixed. Express them in the current jittered input
    // lattice.
    float2 size = float2(inputSize);
    float2 location = (float2(pixel) + 0.5f) * 0.5f - jitter;
    uint2 anchor = upscale ? trace_anchor(pixel, location, size) : pixel;
    float4 hit = hits.read(anchor);
    float3 now = current.read(anchor).rgb;
    float2 residual = location - (float2(anchor) + 0.5f);
    if (upscale) {
        // Renormalize the bilinear footprint within the chosen primitive.
        // Accumulate differences to preserve constant-color fields exactly.
        float3 correction = 0;
        float total = 0;
        int2 base = int2(floor(location - 0.5f));
        for (int y = 0; y <= 1; ++y) {
            for (int x = 0; x <= 1; ++x) {
                int2 q = base + int2(x,y);
                if (any(q < 0) || any(q >= int2(inputSize))) continue;
                if (hits.read(uint2(q)).w != hit.w) continue;
                float2 tent = max(1.f - abs(location - (float2(q) + 0.5f)), 0.f);
                float weight = tent.x * tent.y;
                correction += (current.read(uint2(q)).rgb - now) * weight;
                total += weight;
            }
        }
        now += correction / max(total, 1e-6f);
    }
    float4 result = float4(all(isfinite(now)) ? now : float3(0), 1);
    // Every rejection returns the fresh sample with a new history count.
    do {
        if (!all(isfinite(now)) || camera[4].z != 1 || !all(isfinite(camera[4])) ||
            camera[4].w <= 1 || camera[4].w > 32 || camera[4].w != floor(camera[4].w) ||
            any(abs(camera[4].xy) > 0.5f) ||
            previous.get_width() != extent.x || previous.get_height() != extent.y ||
            previousHits.get_width() != inputSize.x || previousHits.get_height() != inputSize.y) break;
        if (!all(isfinite(hit)) || hit.w < 1 || hit.w != floor(hit.w)) break;
        float zNear = camera[0].w, zFar = camera[3].w;
        float3 offset = hit.xyz - camera[0].xyz;
        float z = dot(offset, camera[3].xyz);
        if (!(zNear > 0 && zFar > zNear && z >= zNear && z <= zFar &&
              camera[1].w > 0 && camera[2].w > 0)) break;
        float2 target = trace_pixel(offset, z, size, camera);
        if (!all(isfinite(target))) break;
        uint2 source, historyPixel;
        if (upscale) {
            // Transport the input hit's motion, not its color coordinate.
            // Undo previous jitter once, then carry the output subpixel
            // offset. Verify the guide that actually supplied that texel.
            float2 projected = 2.f * (target + camera[4].xy + residual);
            if (any(projected < 0) || any(projected >= float2(extent))) break;
            historyPixel = uint2(projected);
            float2 priorLocation = (float2(historyPixel) + 0.5f) * 0.5f - camera[4].xy;
            source = trace_anchor(historyPixel, priorLocation, size);
        } else {
            if (any(target < 0) || any(target >= size)) break;
            source = uint2(target);
            historyPixel = source;
        }
        float2 center = float2(source) + 0.5f;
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
        // A stable primary hit does not imply a stable reflected object.
        // Mirror IDs distinguish rough surfaces (0), sky (-1 or -2 behind glass) and scene
        // geometry (>0). Bound the drift even within one large triangle.
        if (camera[5].w == 1.f) {
            if (mirror.get_width() != inputSize.x || mirror.get_height() != inputSize.y ||
                previousMirror.get_width() != inputSize.x || previousMirror.get_height() != inputSize.y) break;
            float4 reflected = mirror.read(anchor);
            float4 prior = previousMirror.read(source);
            if (!all(isfinite(reflected)) || !all(isfinite(prior)) || reflected.w != prior.w ||
                reflected.w < -2.f || reflected.w != floor(reflected.w)) break;
            if (reflected.w > 0) {
                float path = min(distance(hit.xyz, reflected.xyz), distance(priorHit.xyz, prior.xyz));
                float tolerance = 2.5f * width * (1.f + path / min(z,priorZ));
                if (!isfinite(tolerance) || distance(reflected.xyz, prior.xyz) > tolerance) break;
            }
        }
        float4 old = previous.read(historyPixel);
        if (!all(isfinite(old)) || old.w < 1 || old.w > 32 || old.w != floor(old.w)) break;

        // A stationary ray can accumulate unbiased stochastic samples. For
        // reprojected rays, restrict history to the current triangle's range.
        float3 history = old.rgb;
        // Orbiting a mirror can preserve both the hit point and the pixel
        // while changing its reflected direction.
        bool moved = any(camera[5].xyz != camera[0].xyz);
        // A phase shift alone does not constitute camera motion. Clamping
        // against a different phase would erase detail at the input Nyquist limit.
        float2 motion = upscale ? target + camera[4].xy - (float2(anchor) + 0.5f + jitter)
                                : target - priorPixel;
        if (moved || any(historyPixel != pixel) || any(abs(motion) > 0.001f)) {
            float3 low = now, high = now;
            for (int y = -1; y <= 1; ++y) {
                for (int x = -1; x <= 1; ++x) {
                    int2 q = int2(anchor) + int2(x,y);
                    if (any(q < 0) || any(q >= int2(inputSize))) continue;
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
        // A sample centered on this output pixel contains more detail
        // than an interpolated neighbor. Favor that phase without ever
        // freezing updates or trusting history across a rejected guide.
        float blend = 1.f / count;
        if (upscale) {
            float priority = 0.25f + 3.f * exp2(-16.f * dot(residual,residual));
            blend = min(1.f, priority / count);
        }
        result = float4(mix(history, now, blend), count);
    } while (false);
    resolved.write(result, pixel);
}
