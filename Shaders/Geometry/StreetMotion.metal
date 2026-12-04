#include <metal_stdlib>
using namespace metal;

// Match Street.metal's vertex, instance and camera layouts and world transform.
struct Vertex { float4 point; float4 normal; float4 texcoord; };
struct Instance { float4 originHeading; float4 scaleMaterial; float4 color; };
struct Camera {
    float4x4 viewProjection;
    float4 eye;
    float4 lightPositionRange;
    float4 lightColorIntensity;
    float4 lightRegion;
    float4 directionalLightDirection;
    float4 directionalLightColorIntensity;
    float4 textureFootprintScale;
};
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

vertex MotionVarying street_registered_motion_vertex(uint vid [[vertex_id]],
        const device Vertex *mesh [[buffer(0)]], constant Instance &current [[buffer(1)]],
        constant float4x4 &viewProjection [[buffer(2)]], constant Instance &previous [[buffer(3)]],
        constant MotionUniform &motion [[buffer(4)]]) {
    float3 local = mesh[vid].point.xyz * current.scaleMaterial.xyz;
    float s = sin(current.originHeading.w), c = cos(current.originHeading.w);
    float3 world = current.originHeading.xyz + float3(c*local.x-s*local.z, local.y, s*local.x+c*local.z);
    float ps = sin(previous.originHeading.w), pc = cos(previous.originHeading.w);
    float3 oldWorld = previous.originHeading.xyz + float3(pc*local.x-ps*local.z, local.y, ps*local.x+pc*local.z);
    MotionVarying out;
    out.position = viewProjection * float4(world, 1.0f);
    out.previousClip = motion.previousViewProjection * float4(oldWorld, 1.0f);
    return out;
}

static float4 projectStreetMotion(MotionVarying in, constant MotionUniform &motion) {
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

fragment float4 street_motion_static(MotionVarying in [[stage_in]],
                                     constant MotionUniform &motion [[buffer(0)]]) {
    return projectStreetMotion(in, motion);
}

fragment float registered_mesh_coverage() { return 1.0f; }

constant bool registeredMotionPacked [[function_constant(13)]];
constant float registeredDepthScale = 16777216.0f; // 2^24
constant uint registeredDepthMask = 0x01ffffffu;

constant uint staticSurfaceFlag = 0x80000000u;
constant uint staticDepthMask = 0x0003ffffu;
constant float staticDepthMinimum = 0.875f;
constant float staticDepthStep = 0x1p-21f;
constant float staticDepthUncertainty = 0x1.4p-22f; // half a step plus one Float ULP near 1

static uint sampledSurfaceID(uint2 sampleValue, bool packed) {
    if (!packed) return sampleValue.x;
    if ((sampleValue.x & staticSurfaceFlag) == 0u) return sampleValue.x >> 25;
    return staticSurfaceFlag | ((sampleValue.x & ~staticSurfaceFlag) >> 18);
}

static float sampledDepth(uint2 sampleValue, bool packed) {
    if (!packed) return as_type<float>(sampleValue.y);
    if ((sampleValue.x & staticSurfaceFlag) == 0u) return float(sampleValue.x & registeredDepthMask) / registeredDepthScale;
    return staticDepthMinimum + float(sampleValue.x & staticDepthMask) * staticDepthStep;
}

static uint2 encodeStaticSurface(uint face, float depth, bool packed) {
    if (!packed) return uint2(staticSurfaceFlag | face, as_type<uint>(depth));
    if (face == 0u || face > 0x1fffu || !isfinite(depth) || depth < staticDepthMinimum || depth > 1.0f - staticDepthStep) return uint2(0u);
    uint code = uint(rint((depth - staticDepthMinimum) / staticDepthStep));
    return uint2(staticSurfaceFlag | (face << 18) | code, 0u);
}

struct RegisteredOutput {
    float4 motion [[color(0)]];
    uint2 sampledSurface [[color(1)]];
};

fragment RegisteredOutput street_combined_motion_static(MotionVarying in [[stage_in]],
        constant MotionUniform &motion [[buffer(0)]], texture2d<float, access::read> coverage [[texture(0)]]) {
    RegisteredOutput out = { float4(0.0f), uint2(0u) };
    if (in.position.z < 1.0f && coverage.read(uint2(in.position.xy)).r == 1.0f) {
        out.motion = projectStreetMotion(in, motion);
    }
    return out;
}

static bool matchesStreetSurface(MotionVarying in, float2 displacement, uint identity, bool packed,
                                 float2 viewport, texture2d<uint, access::read> priorSurface) {
    float2 pixel = in.position.xy + displacement;
    float2 cell = floor(pixel);
    if (any(abs(pixel - (cell + 0.5f)) > 0.125f)) return false;
    int2 coordinate = int2(cell);
    if (any(coordinate < 1) || any(coordinate + 1 >= int2(viewport))) return false;
    uint2 center = priorSurface.read(uint2(coordinate)).rg;
    if (sampledSurfaceID(center, packed) != identity) return false;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            if (x == 0 && y == 0) continue;
            if (sampledSurfaceID(priorSurface.read(uint2(coordinate + int2(x, y))).rg, packed) != identity) return false;
        }
    }
    float depth = sampledDepth(center, packed);
    float expected = in.previousClip.z / in.previousClip.w;
    float uncertainty = 0.0f;
    if (packed) uncertainty = (identity & staticSurfaceFlag) != 0u ? staticDepthUncertainty : (0.5f / registeredDepthScale);
    return isfinite(depth) && abs(expected - depth) <= 0.00001f - uncertainty;
}

fragment RegisteredOutput street_registered_motion(MotionVarying in [[stage_in]],
        constant MotionUniform &motion [[buffer(0)]], constant uint2 &slots [[buffer(1)]],
        texture2d<float, access::read> coverage [[texture(0)]],
        texture2d<uint, access::read> priorSurface [[texture(1)]]) {
    RegisteredOutput out = { float4(0.0f), uint2(0u) };
    // Accept a projection only if this is the sole matching current fragment.
    if (in.position.z >= 1.0f || coverage.read(uint2(in.position.xy)).r != 1.0f) return out;
    if (registeredMotionPacked) {
        uint depthCode = uint(rint(saturate(in.position.z) * registeredDepthScale));
        out.sampledSurface = uint2((slots.x << 25) | depthCode, 0u);
    } else {
        out.sampledSurface = uint2(slots.x, as_type<uint>(in.position.z));
    }
    out.motion = projectStreetMotion(in, motion);
    if (out.motion.b == 0.0f || slots.y == 0u) return out;

    if (matchesStreetSurface(in, out.motion.xy, slots.y, registeredMotionPacked,
                             motion.viewportAndPair.xy, priorSurface)) out.motion.a = 1.0f;
    return out;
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

fragment RegisteredOutput street_combined_motion_static_history(HistoryVarying in [[stage_in]],
        constant MotionUniform &motion [[buffer(0)]], texture2d<float, access::read> coverage [[texture(0)]],
        texture2d<uint, access::read> priorSurface [[texture(1)]]) {
    RegisteredOutput out = { float4(0.0f), uint2(0u) };
    if (in.position.z >= 1.0f || coverage.read(uint2(in.position.xy)).r != 1.0f) return out;
    // Static face IDs are scoped to one immutable renderer generation.
    uint identity = in.identity | staticSurfaceFlag;
    out.sampledSurface = encodeStaticSurface(in.identity, in.position.z, registeredMotionPacked);
    MotionVarying geometry = { in.position, in.previousClip };
    out.motion = projectStreetMotion(geometry, motion);
    if (out.motion.b != 0.0f && out.sampledSurface.x != 0u &&
        matchesStreetSurface(geometry, out.motion.xy, identity, registeredMotionPacked,
                             motion.viewportAndPair.xy, priorSurface)) {
        out.motion.a = 1.0f;
    }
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

// Separate opt-in experiment: previous clip and world data are perspective
// interpolated from the same immutable static box face.
struct SubpixelVarying {
    float4 position [[position]];
    float4 previousClip;
    float3 world;
    float3 normal;
    uint identity [[flat]];
};
struct HistoryEyes { float4 current; float4 previous; };

vertex SubpixelVarying street_history_subpixel_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
        const device Vertex *mesh [[buffer(0)]], const device Instance *instances [[buffer(1)]],
        constant Camera &camera [[buffer(2)]], constant MotionUniform &motion [[buffer(4)]]) {
    const Instance prop = instances[iid];
    float3 local = mesh[vid].point.xyz * prop.scaleMaterial.xyz;
    float sn = sin(prop.originHeading.w), cs = cos(prop.originHeading.w);
    float3 world = prop.originHeading.xyz + float3(cs*local.x-sn*local.z, local.y, sn*local.x+cs*local.z);
    float3 n = mesh[vid].normal.xyz;
    SubpixelVarying out;
    out.position = camera.viewProjection * float4(world, 1.0f);
    out.previousClip = motion.previousViewProjection * float4(world, 1.0f);
    out.world = world;
    out.normal = float3(cs*n.x-sn*n.z, n.y, sn*n.x+cs*n.z);
    out.identity = iid * 6u + vid / 6u + 1u;
    return out;
}

static bool stableStaticFaceAngles(SubpixelVarying in, constant HistoryEyes &eyes) {
    // Both camera positions must see the outward face with a margin from grazing.
    if (eyes.current.w != 1.0f || eyes.previous.w != 1.0f || !all(isfinite(eyes.current)) ||
        !all(isfinite(eyes.previous)) || !all(isfinite(in.world)) || !all(isfinite(in.normal))) return false;
    float n2 = dot(in.normal, in.normal);
    if (!isfinite(n2) || n2 < 1e-8f) return false;
    float3 n = in.normal * rsqrt(n2), toCurrent = eyes.current.xyz - in.world, toPrevious = eyes.previous.xyz - in.world;
    float current2 = dot(toCurrent, toCurrent), previous2 = dot(toPrevious, toPrevious);
    if (!isfinite(current2) || !isfinite(previous2) || current2 < 1e-8f || previous2 < 1e-8f ||
        dot(n, toCurrent * rsqrt(current2)) < 0.15f || dot(n, toPrevious * rsqrt(previous2)) < 0.15f) return false;
    return true;
}

static bool matchesPlanarDepth(float4 depths, float2 fraction, float expected, float uncertainty) {
    if (!all(isfinite(depths)) || any(depths < 0.0f) || any(depths > 1.0f) ||
        max(max(depths.x, depths.y), max(depths.z, depths.w)) -
        min(min(depths.x, depths.y), min(depths.z, depths.w)) > 0.00016f - 2.0f * uncertainty ||
        abs((depths.x + depths.w) - (depths.y + depths.z)) > 0.000002f - 4.0f * uncertainty) return false;
    float top = mix(depths.x, depths.y, fraction.x);
    float bottom = mix(depths.z, depths.w, fraction.x);
    float reconstructed = mix(top, bottom, fraction.y);
    return isfinite(expected) && all(abs(depths - expected) <= 0.00014f - uncertainty) &&
           abs(expected - reconstructed) <= 0.00001f - uncertainty;
}

fragment RegisteredOutput street_combined_motion_static_subpixel(SubpixelVarying in [[stage_in]],
        constant MotionUniform &motion [[buffer(0)]], constant HistoryEyes &eyes [[buffer(1)]],
        texture2d<float, access::read> coverage [[texture(0)]], texture2d<uint, access::read> priorSurface [[texture(1)]]) {
    RegisteredOutput out = { float4(0.0f), uint2(0u) };
    if (in.position.z >= 1.0f || coverage.read(uint2(in.position.xy)).r != 1.0f) return out;
    uint identity = in.identity | staticSurfaceFlag;
    out.sampledSurface = encodeStaticSurface(in.identity, in.position.z, registeredMotionPacked);
    MotionVarying geometry = { in.position, in.previousClip };
    out.motion = projectStreetMotion(geometry, motion);
    if (out.motion.b == 0.0f || out.sampledSurface.x == 0u || !stableStaticFaceAngles(in, eyes)) return out;

    float2 samplePosition = in.position.xy + out.motion.xy - 0.5f;
    int2 first = int2(floor(samplePosition));
    if (any(first < 1) || any(first + 2 >= int2(motion.viewportAndPair.xy))) return out;
    for (int y = -1; y <= 2; ++y) {
        for (int x = -1; x <= 2; ++x) {
            if (sampledSurfaceID(priorSurface.read(uint2(first + int2(x, y))).rg, registeredMotionPacked) != identity) return out;
        }
    }
    uint2 base = uint2(first);
    float d00 = sampledDepth(priorSurface.read(base).rg, registeredMotionPacked);
    float d10 = sampledDepth(priorSurface.read(base + uint2(1, 0)).rg, registeredMotionPacked);
    float d01 = sampledDepth(priorSurface.read(base + uint2(0, 1)).rg, registeredMotionPacked);
    float d11 = sampledDepth(priorSurface.read(base + uint2(1, 1)).rg, registeredMotionPacked);
    float2 fraction = samplePosition - float2(first);
    float depth = in.previousClip.z / in.previousClip.w;
    float uncertainty = registeredMotionPacked ? staticDepthUncertainty : 0.0f;
    if (matchesPlanarDepth(float4(d00, d10, d01, d11), fraction, depth, uncertainty)) out.motion.a = 1.0f;
    return out;
}

fragment HistoryOutput street_history_subpixel_static(SubpixelVarying in [[stage_in]],
        constant MotionUniform &motion [[buffer(0)]], constant HistoryEyes &eyes [[buffer(1)]],
        depth2d<float> oldDepth [[texture(0)]], texture2d<uint, access::read> oldIdentity [[texture(1)]]) {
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

    if (!stableStaticFaceAngles(in, eyes)) return out;

    // A 4x4 identity neighborhood surrounds the four pixel centers that
    // bracket the projected position. Unsupported/other faces fail closed.
    float2 samplePosition = previousPixel - 0.5f;
    int2 first = int2(floor(samplePosition));
    if (first.x < 1 || first.y < 1 || first.x + 2 >= int(motion.viewportAndPair.x) ||
        first.y + 2 >= int(motion.viewportAndPair.y) || in.identity == 0u) return out;
    for (int y = -1; y <= 2; ++y) {
        for (int x = -1; x <= 2; ++x) {
            if (oldIdentity.read(uint2(first + int2(x, y))).r != in.identity) return out;
        }
    }
    constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
    float2 size = motion.viewportAndPair.xy;
    float d00 = oldDepth.sample(nearest, (float2(first) + float2(0.5f, 0.5f)) / size);
    float d10 = oldDepth.sample(nearest, (float2(first) + float2(1.5f, 0.5f)) / size);
    float d01 = oldDepth.sample(nearest, (float2(first) + float2(0.5f, 1.5f)) / size);
    float d11 = oldDepth.sample(nearest, (float2(first) + float2(1.5f, 1.5f)) / size);
    float4 depths = float4(d00, d10, d01, d11);
    float2 fraction = samplePosition - float2(first);
    if (matchesPlanarDepth(depths, fraction, previous.z / previous.w, 0.0f)) out.motion.a = 1.0f;
    return out;
}
