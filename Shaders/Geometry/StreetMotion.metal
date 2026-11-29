#include <metal_stdlib>
using namespace metal;

// Match Street.metal's vertex, instance and camera layouts and world transform.
struct Vertex { float4 point; float4 normal; float4 texcoord; };
struct Instance { float4 originHeading; float4 scaleMaterial; float4 color; };
struct Camera { float4x4 viewProjection; float4 eye; float4 lightPositionRange; float4 lightColorIntensity; float4 lightRegion; };
struct MotionUniform { float4x4 previousViewProjection; float4 viewportAndPair; };
struct MotionVarying { float4 position [[position]]; float4 previousClip; };

// The current world position is projected through both unjittered cameras;
// moving/decorative geometry uses the invalid fragment.
vertex MotionVarying street_motion_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                         const device Vertex *mesh [[buffer(0)]],
                                         const device Instance *instances [[buffer(1)]],
                                         constant Camera &camera [[buffer(2)]],
                                         constant MotionUniform &motion [[buffer(4)]]) {
    const Instance prop = instances[iid];
    float3 local = mesh[vid].point.xyz * prop.scaleMaterial.xyz;
    float sn = sin(prop.originHeading.w), cs = cos(prop.originHeading.w);
    float3 world = prop.originHeading.xyz + float3(cs*local.x-sn*local.z, local.y, sn*local.x+cs*local.z);
    MotionVarying out;
    out.position = camera.viewProjection * float4(world, 1.0f);
    out.previousClip = motion.previousViewProjection * float4(world, 1.0f);
    return out;
}

fragment float4 street_motion_static(MotionVarying in [[stage_in]],
                                     constant MotionUniform &motion [[buffer(0)]]) {
    float4 previous = in.previousClip;
    if (motion.viewportAndPair.z < 0.5f || !all(isfinite(previous)) || previous.w <= 0.0f ||
        previous.z < 0.0f || previous.z > previous.w) return float4(0.0f);
    float2 ndc = previous.xy / previous.w;
    if (any(ndc < -1.0f) || any(ndc > 1.0f)) return float4(0.0f);
    float2 previousPixel = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f) * motion.viewportAndPair.xy;
    if (any(previousPixel < 0.0f) || any(previousPixel >= motion.viewportAndPair.xy)) return float4(0.0f);
    float2 displacement = previousPixel - in.position.xy;
    if (!all(isfinite(displacement))) return float4(0.0f);
    // B is static-point projection availability. A remains zero: previous
    // depth, identity, disocclusion and temporal reuse are unverified.
    return float4(displacement, 1.0f, 0.0f);
}

fragment float4 street_motion_unsupported() { return float4(0.0f); }

// Stable only within the immutable static instance buffer of this renderer.
// Each box has 36 vertices in six faces; zero is reserved for unsupported pixels.
struct HistoryVarying { float4 position [[position]]; float4 previousClip; uint identity [[flat]]; };
struct HistoryOutput { float4 motion [[color(0)]]; uint identity [[color(1)]]; };

vertex HistoryVarying street_history_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                           const device Vertex *mesh [[buffer(0)]],
                                           const device Instance *instances [[buffer(1)]],
                                           constant Camera &camera [[buffer(2)]],
                                           constant MotionUniform &motion [[buffer(4)]]) {
    const Instance prop = instances[iid];
    float3 local = mesh[vid].point.xyz * prop.scaleMaterial.xyz;
    float sn = sin(prop.originHeading.w), cs = cos(prop.originHeading.w);
    float3 world = prop.originHeading.xyz + float3(cs*local.x-sn*local.z, local.y, sn*local.x+cs*local.z);
    HistoryVarying out;
    out.position = camera.viewProjection * float4(world, 1.0f);
    out.previousClip = motion.previousViewProjection * float4(world, 1.0f);
    out.identity = iid * 6u + vid / 6u + 1u;
    return out;
}

fragment HistoryOutput street_history_static(HistoryVarying in [[stage_in]],
                                             constant MotionUniform &motion [[buffer(0)]],
                                             depth2d<float> oldDepth [[texture(0)]],
                                             texture2d<uint, access::read> oldIdentity [[texture(1)]]) {
    HistoryOutput out = { float4(0.0f), in.identity };
    float4 previous = in.previousClip;
    if (motion.viewportAndPair.z < 0.5f || !all(isfinite(previous)) || previous.w <= 0.0f ||
        previous.z < 0.0f || previous.z > previous.w) return out;
    float2 ndc = previous.xy / previous.w;
    if (any(ndc < -1.0f) || any(ndc > 1.0f)) return out;
    float2 previousPixel = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f) * motion.viewportAndPair.xy;
    if (any(previousPixel < 0.0f) || any(previousPixel >= motion.viewportAndPair.xy)) return out;
    float2 displacement = previousPixel - in.position.xy;
    if (!all(isfinite(displacement))) return out;
    out.motion = float4(displacement, 1.0f, 0.0f);

    // Reject near a previous pixel boundary. Compare the nearest pixel's exact
    // identity and normalized Metal depth; no filtered identity/depth sampling.
    float2 cell = floor(previousPixel);
    if (any(abs(previousPixel - (cell + 0.5f)) > 0.125f)) return out;
    uint2 coordinate = uint2(cell);
    if (coordinate.x == 0u || coordinate.y == 0u ||
        coordinate.x + 1u >= uint(motion.viewportAndPair.x) ||
        coordinate.y + 1u >= uint(motion.viewportAndPair.y)) return out;
    uint oldID = oldIdentity.read(coordinate).r;
    if (oldID != in.identity || oldID == 0u) return out;
    // Fail closed near sampled identity edges, including unsupported occluders.
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            if (x == 0 && y == 0) continue; // Already read the center.
            if (oldIdentity.read(uint2(int2(coordinate) + int2(x, y))).r != oldID) return out;
        }
    }
    constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
    float stored = oldDepth.sample(nearest, (cell + 0.5f) / motion.viewportAndPair.xy);
    float expected = previous.z / previous.w;
    if (isfinite(stored) && isfinite(expected) && abs(expected - stored) <= 0.00001f) out.motion.a = 1.0f;
    return out;
}

fragment HistoryOutput street_history_unsupported() {
    HistoryOutput out = { float4(0.0f), 0u };
    return out;
}
