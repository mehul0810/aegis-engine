#include <metal_stdlib>
using namespace metal;

#ifndef AEGIS_SURFACE_LIBRARY
struct Vertex { float4 point; float4 normal; float4 texcoord; };
struct Instance { float4 originHeading; float4 scaleMaterial; float4 color; };
struct SnapshotInstance { float4 origin; float4 orientation; float4 scale; };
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

// One deterministic fall per instance. Clip each trail to the authored
// volume and cap its projected length so near-camera work stays bounded.
struct RainVertex {
    float4 position [[position]];
    float2 uv;
    float opacity;
};

static float rain_random(uint seed) {
    seed ^= seed >> 16;
    seed *= 0x7feb352du;
    seed ^= seed >> 15;
    seed *= 0x846ca68bu;
    seed ^= seed >> 16;
    return float(seed >> 8) * (1.f / 16777216.f);
}

vertex RainVertex street_rain_vertex(uint id [[vertex_id]], uint drop [[instance_id]],
        constant float4 *field [[buffer(0)]], constant Camera &camera [[buffer(2)]]) {
    float3 unit = float3(rain_random(drop*3+1), 1.f-fract(rain_random(drop*3+2)+field[0].w),
                         rain_random(drop*3+3));
    float3 head = field[0].xyz + unit * field[1].xyz;
    float lengthMeters = min(0.12f, (1.f-unit.y)*field[1].y);
    float2 drift = field[2].zw;
    bool windy = any(drift != 0.f);
    float size = 1.f;
    if (windy) {
        size = rain_random(drop+16384u);
        drift *= mix(1.f, 0.68f, size);
        // Sample the top in a reduced rectangle so both endpoints (and
        // therefore the entire swept segment) stay inside the emitter.
        float2 travel = clamp(drift, -field[1].xz, field[1].xz);
        float2 start = max(-travel, 0.f) + unit.xz * (field[1].xz - abs(travel));
        head.xz = field[0].xz + start + travel * (1.f-unit.y);
        drift = travel;
        lengthMeters = min(lengthMeters, mix(0.045f, 0.12f, size));
    }
    float4 a = camera.viewProjection * float4(head,1);
    float4 b = a + camera.viewProjection[1] * lengthMeters;
    if (windy && field[1].y > 0.f) {
        b -= (camera.viewProjection[0] * drift.x + camera.viewProjection[2] * drift.y)
           * (lengthMeters / field[1].y);
    }
    if (!all(isfinite(a)) || !all(isfinite(b)) || min(a.w,b.w) < 0.45f)
        return {float4(0,0,-1,1),float2(0),0};
    float2 viewport = field[2].xy;
    float2 span = (b.xy/b.w - a.xy/a.w) * viewport * 0.5f;
    float pixels = length(span);
    if (!isfinite(pixels) || pixels < 0.25f)
        return {float4(0,0,-1,1),float2(0),0};
    const float2 corners[6] = { {-1,0},{1,0},{1,1},{-1,0},{1,1},{-1,1} };
    float2 uv = corners[id];
    float2 side = float2(-span.y, span.x) / pixels;
    float t = uv.y * min(1.f, 64.f / pixels);
    float3 ndc = mix(a.xyz/a.w, b.xyz/b.w, t);
    ndc.xy += side * uv.x * 1.8f / viewport;
    float opacity = field[1].w * smoothstep(0.45f,1.f,a.w) * min(0.26f,0.52f/a.w);
    if (windy) opacity *= mix(0.3f, 1.f, size) * smoothstep(0.f, 0.035f, unit.y);
    return {float4(ndc,1),uv,opacity};
}

fragment float4 street_rain_fragment(RainVertex in [[stage_in]]) {
    float alpha = in.opacity * (1.f-abs(in.uv.x)) * (1.f-in.uv.y);
    return float4(0.67f,0.78f,0.88f,alpha);
}

static bool hasConfiguredDirectionalLight(constant Camera &camera) {
    return camera.directionalLightDirection.w > 0.5f;
}

static float3 directionalLightDirection(constant Camera &camera, float3 fallback) {
    return hasConfiguredDirectionalLight(camera)
        ? normalize(camera.directionalLightDirection.xyz)
        : normalize(fallback);
}

static float3 directionalLightRadiance(constant Camera &camera, float3 fallback) {
    return hasConfiguredDirectionalLight(camera)
        ? camera.directionalLightColorIntensity.rgb * camera.directionalLightColorIntensity.w
        : fallback;
}
struct DirectionalShadow {
    float4x4 viewProjection;
    float4 parameters;
    float4x4 farViewProjection;
    float4 farParameters;
    float4 depthPlane;
    float4 depthSelection;
};
struct Environment { float4 upper; float4 lower; };
struct Varying { float4 position [[position]]; float3 world; float3 eyeRelative; float2 grainXZ; float3 normal; float4 color; float material; float2 uv; uint surface [[flat]]; float4 tangent; };

static float3 instance_normal(float3 normal, float3 scale) {
    bool3 collapsed = abs(scale) < 1e-8f;
    float3 safeScale = select(scale, float3(1), collapsed);
    float3 result = normal * select(1.0f / safeScale, float3(0), collapsed);
    return dot(result, result) < 1e-8f ? normal : result;
}

vertex Varying street_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                            const device Vertex *mesh [[buffer(0)]],
                            const device Instance *instances [[buffer(1)]],
                            constant Camera &camera [[buffer(2)]]) {
    const Vertex meshVertex = mesh[vid];
    const Instance prop = instances[iid];
    float3 local = meshVertex.point.xyz * prop.scaleMaterial.xyz;
    float sn = sin(prop.originHeading.w);
    float cs = cos(prop.originHeading.w);
    float3 world = prop.originHeading.xyz + float3(cs*local.x-sn*local.z, local.y, sn*local.x+cs*local.z);
    // A normal transforms by the inverse transpose. This matters for
    // sloped surfaces when the instance has different scales on each axis.
    float3 n = normalize(instance_normal(meshVertex.normal.xyz, prop.scaleMaterial.xyz));
    Varying out;
    out.position = camera.viewProjection * float4(world, 1.0);
    out.world = world;
    out.grainXZ = world.xz;
    out.eyeRelative = world - camera.eye.xyz;
    out.normal = float3(cs*n.x-sn*n.z,n.y,sn*n.x+cs*n.z);
    out.color = prop.color;
    out.material = prop.scaleMaterial.w;
    out.uv = meshVertex.texcoord.xy;
    out.surface = uint(prop.color.a);
    out.tangent = float4(0, 0, 0, 1);
    return out;
}

static float3 snapshot_rotate(float3 value, float4 orientation) {
    return value + 2.0f * cross(orientation.xyz,
        cross(orientation.xyz, value) + orientation.w * value);
}

static Varying snapshot_transform(Vertex meshVertex, SnapshotInstance instance, constant Camera &camera,
                                  float4 materialTint, float4 tangent) {
    float3 local = meshVertex.point.xyz * instance.scale.xyz;
    float3 world = snapshot_rotate(local, instance.orientation) + instance.origin.xyz;
    float3 localNormal = meshVertex.normal.xyz / instance.scale.xyz;
    float3 normal = snapshot_rotate(localNormal, instance.orientation);
    Varying out;
    out.position = camera.viewProjection * float4(world, 1.0f);
    out.world = world;
    // Rebased snapshot origins must not change a rigid mesh's grain.
    out.grainXZ = local.xz;
    out.eyeRelative = world - camera.eye.xyz;
    out.normal = normalize(normal);
    out.color = materialTint;
    out.material = 0.0f;
    out.uv = meshVertex.texcoord.xy;
    out.surface = 0;
    out.tangent = float4(snapshot_rotate(tangent.xyz * instance.scale.xyz, instance.orientation),
                         tangent.w * instance.scale.w);
    return out;
}

vertex Varying street_snapshot_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                      const device Vertex *mesh [[buffer(0)]],
                                      const device SnapshotInstance *instances [[buffer(1)]],
                                      constant Camera &camera [[buffer(2)]],
                                      constant float4 &materialTint [[buffer(4)]]) {
    return snapshot_transform(mesh[vid], instances[iid], camera, materialTint, float4(0, 0, 0, 1));
}

// Topology and UV correspondence are checked when the mesh table is built.
// The dedicated pipeline leaves rigid draws and their bindings unchanged.
vertex Varying street_snapshot_vertex_blend(uint vid [[vertex_id]], uint iid [[instance_id]],
                                            const device Vertex *mesh [[buffer(0)]],
                                            const device SnapshotInstance *instances [[buffer(1)]],
                                            constant Camera &camera [[buffer(2)]],
                                            const device Vertex *target [[buffer(3)]],
                                            constant float4 &materialTint [[buffer(4)]]) {
    SnapshotInstance instance = instances[iid];
    float weight = instance.origin.w;
    Vertex v = mesh[vid];
    v.point = mix(v.point, target[vid].point, weight);
    float3 n = mix(v.normal.xyz, target[vid].normal.xyz, weight);
    // Opposed normals on a folded seam may cancel at the midpoint.
    v.normal.xyz = dot(n, n) > 1e-8f ? n : v.normal.xyz;
    return snapshot_transform(v, instance, camera, materialTint, float4(0, 0, 0, 1));
}

vertex Varying street_snapshot_vertex_tangent(uint vid [[vertex_id]], uint iid [[instance_id]],
                                              const device Vertex *mesh [[buffer(0)]],
                                              const device SnapshotInstance *instances [[buffer(1)]],
                                              constant Camera &camera [[buffer(2)]],
                                              const device float4 *tangents [[buffer(3)]],
                                              constant float4 &materialTint [[buffer(4)]]) {
    return snapshot_transform(mesh[vid], instances[iid], camera, materialTint, tangents[vid]);
}

// Repeat the indexed color pass's projection exactly. A precomposed model
// matrix can round differently and leave holes in an equal-depth motion pass.
struct SnapshotMotionVertex {
    float4 position [[position]];
    float4 previous;
};

static float4 snapshot_motion_position(uint id, const device Vertex *mesh, const device Vertex *target,
                                       SnapshotInstance instance, constant Camera &camera) {
    Vertex v = mesh[id];
    if (instance.origin.w > 0.f) v.point = mix(v.point, target[id].point, instance.origin.w);
    return snapshot_transform(v, instance, camera, 1.f, float4(0,0,0,1)).position;
}

vertex SnapshotMotionVertex street_snapshot_motion_vertex(
        uint id [[vertex_id]], const device Vertex *mesh [[buffer(0)]],
        const device Vertex *target [[buffer(1)]], const device Vertex *previous [[buffer(2)]],
        const device Vertex *previousTarget [[buffer(3)]], constant SnapshotInstance &instance [[buffer(4)]],
        constant SnapshotInstance &oldInstance [[buffer(5)]], constant Camera &raster [[buffer(6)]],
        constant Camera &prior [[buffer(7)]]) {
    return {snapshot_motion_position(id, mesh, target, instance, raster),
            snapshot_motion_position(id, previous, previousTarget, oldInstance, prior)};
}

fragment half2 street_snapshot_motion_fragment(SnapshotMotionVertex in [[stage_in]],
                                               constant float4 &sizeAndJitter [[buffer(0)]]) {
    // The clear plane never wins the color pass's strict less-than test.
    if (in.position.z >= 1.f) discard_fragment();
    float2 size = sizeAndJitter.xy;
    // A clipped point has no prior sample. Point beyond the nearer edge,
    // even after jitter, so a similar-depth wall cannot supply history.
    // Check exponent bits explicitly under the snapshot library's fast math.
    if (any((as_type<uint4>(in.previous) & 0x7f800000u) == 0x7f800000u) ||
        in.previous.w <= 1e-6f || in.previous.z < 0.f || in.previous.z >= in.previous.w)
        return half2(in.position.x < size.x * 0.5f ? -size.x : size.x, 0.f);
    float2 oldPixel = (in.previous.xy / in.previous.w * float2(.5f,-.5f) + .5f) * size;
    return half2(clamp(oldPixel - (in.position.xy - sizeAndJitter.zw), -size, size));
}

// Only normal-mapped meshes bind the separately validated tangent buffer.
vertex Varying street_vertex_tangent(uint vid [[vertex_id]], uint iid [[instance_id]],
                                     const device Vertex *mesh [[buffer(0)]],
                                     const device Instance *instances [[buffer(1)]],
                                     constant Camera &camera [[buffer(2)]],
                                     const device float4 *tangents [[buffer(3)]]) {
    const Vertex meshVertex = mesh[vid];
    const Instance prop = instances[iid];
    float3 local = meshVertex.point.xyz * prop.scaleMaterial.xyz;
    float sn = sin(prop.originHeading.w), cs = cos(prop.originHeading.w);
    float3 world = prop.originHeading.xyz + float3(cs*local.x-sn*local.z, local.y, sn*local.x+cs*local.z);
    float3 n = normalize(instance_normal(meshVertex.normal.xyz, prop.scaleMaterial.xyz));
    float4 tangent = tangents[vid];
    tangent.xyz *= prop.scaleMaterial.xyz;
    float handedness = prop.scaleMaterial.x * prop.scaleMaterial.y * prop.scaleMaterial.z < 0 ? -1.0f : 1.0f;
    Varying out;
    out.position = camera.viewProjection * float4(world, 1.0);
    out.world = world;
    out.grainXZ = world.xz;
    out.eyeRelative = world - camera.eye.xyz;
    out.normal = float3(cs*n.x-sn*n.z, n.y, sn*n.x+cs*n.z);
    out.color = prop.color;
    out.material = prop.scaleMaterial.w;
    out.uv = meshVertex.texcoord.xy;
    out.surface = uint(prop.color.a);
    out.tangent = float4(cs*tangent.x-sn*tangent.z, tangent.y, sn*tangent.x+cs*tangent.z, tangent.w * handedness);
    return out;
}

vertex float4 street_shadow_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                   const device Vertex *mesh [[buffer(0)]],
                                   const device Instance *instances [[buffer(1)]],
                                   constant DirectionalShadow &shadow [[buffer(2)]]) {
    const Instance prop = instances[iid];
    float3 local = mesh[vid].point.xyz * prop.scaleMaterial.xyz;
    float sn = sin(prop.originHeading.w), cs = cos(prop.originHeading.w);
    float3 world = prop.originHeading.xyz + float3(cs*local.x-sn*local.z, local.y, sn*local.x+cs*local.z);
    return shadow.viewProjection * float4(world, 1.0f);
}

static float3 shadow_position(float3 world, float4x4 projection) {
    float4 clip = projection * float4(world, 1.0f);
    return clip.xyz / clip.w;
}

static float2 shadow_uv(float3 position) {
    return float2(position.x * 0.5f + 0.5f, 0.5f - position.y * 0.5f);
}

static float2 shadow_slope(float2 uv, float depth) {
    float2 dx = dfdx(uv), dy = dfdy(uv);
    float zx = dfdx(depth), zy = dfdy(depth);
    float determinant = dx.x * dy.y - dx.y * dy.x;
    if (abs(determinant) <= 1e-12f) return float2(0.0f);
    return float2(zx * dy.y - zy * dx.y, zy * dx.x - zx * dy.x) / determinant;
}

// Clamp each tap to the texel centers of its own tile, never the adjacent map.
static float2 shadow_atlas_uv(float2 uv, int tile, float texel) {
    if (tile < 0) return uv;
    float halfTexel = texel * 0.5f;
    uv.x = (clamp(uv.x, halfTexel, 1.0f - halfTexel) + float(tile)) * 0.5f;
    return uv;
}

static float shadow_layer(float3 position, float2 uv, float2 gradient, float4 parameters,
                          depth2d<float> shadowMap, int tile) {
    bool outside = any(uv < 0.0f) || any(uv > 1.0f) || position.z < 0.0f || position.z > 1.0f;
    constexpr sampler comparison(coord::normalized, address::clamp_to_edge, filter::nearest, compare_func::less_equal);
    float reference = position.z - parameters.x;
    float2 center = shadow_atlas_uv(uv, tile, parameters.z);
    if (parameters.y < 0.5f) {
        return outside ? 1.0f : shadowMap.sample_compare(comparison, center, reference);
    }
    // Preserve the lit side and reduce the kernel near a contact.
    if (outside) return 1.0f;
    float centerVisibility = shadowMap.sample_compare(comparison, center, reference);
    if (centerVisibility >= 1.0f) return centerVisibility;
    constexpr sampler nearestDepth(coord::normalized, address::clamp_to_edge, filter::nearest);
    float centerDepth = shadowMap.sample(nearestDepth, center);
    float inverseDepthRange = parameters.w;
    float separation = (position.z - centerDepth - parameters.x) / inverseDepthRange;
    float radiusScale = smoothstep(0.05f, 0.5f, max(separation, 0.0f));
    float offset = parameters.z * radiusScale;
    float maximumSlope = 0.5f * inverseDepthRange;
    float visibility = 0.0f;
    float left = 0.0f, right = 0.0f, up = 0.0f, down = 0.0f;
    float upperLeft = 0.0f, upperRight = 0.0f, lowerLeft = 0.0f, lowerRight = 0.0f;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float2 delta = float2(x, y) * offset;
            float slope = clamp(dot(gradient, delta), -maximumSlope, maximumSlope);
            float tap = shadowMap.sample_compare(comparison, shadow_atlas_uv(uv + delta, tile, parameters.z), reference + slope);
            visibility += tap;
            if (y == 0 && x == -1) left = tap;
            if (y == 0 && x == 1) right = tap;
            if (x == 0 && y == -1) up = tap;
            if (x == 0 && y == 1) down = tap;
            if (x == -1 && y == -1) upperLeft = tap;
            if (x == 1 && y == -1) upperRight = tap;
            if (x == -1 && y == 1) lowerLeft = tap;
            if (x == 1 && y == 1) lowerRight = tap;
        }
    }
    // A blocker thinner than the kernel on both sides of an axis would
    // otherwise disappear. Preserve its hard center, including narrow jambs.
    if (left + right >= 2.0f || up + down >= 2.0f ||
        upperLeft + lowerRight >= 2.0f || upperRight + lowerLeft >= 2.0f) return centerVisibility;
    return mix(centerVisibility, visibility / 9.0f, 0.5f * radiusScale * radiusScale);
}

static float shadow_visibility(float3 world, constant DirectionalShadow &shadow, depth2d<float> shadowMap) {
    float3 nearPosition = shadow_position(world, shadow.viewProjection);
    float2 nearUV = shadow_uv(nearPosition);
    bool filtered = shadow.parameters.y >= 0.5f;
    float2 nearSlope = filtered ? shadow_slope(nearUV, nearPosition.z) : float2(0.0f);
    if (shadow.farParameters.z == 0.0f) {
        return shadow_layer(nearPosition, nearUV, nearSlope, shadow.parameters, shadowMap, -1);
    }

    float3 farPosition = shadow_position(world, shadow.farViewProjection);
    float2 farUV = shadow_uv(farPosition);
    // Derivatives must be evaluated uniformly before selecting by receiver coverage.
    float2 farSlope = filtered ? shadow_slope(farUV, farPosition.z) : float2(0.0f);
    if (shadow.depthSelection.w > 0.0f) {
        float depth = dot(float4(world, 1.0f), shadow.depthPlane);
        if (depth >= shadow.depthSelection.w) return 1.0f;
        if (depth <= shadow.depthSelection.x) {
            return shadow_layer(nearPosition, nearUV, nearSlope, shadow.parameters, shadowMap, 0);
        }
        float farVisibility = shadow_layer(farPosition, farUV, farSlope, shadow.farParameters, shadowMap, 1);
        if (depth >= shadow.depthSelection.y) {
            return mix(farVisibility, 1.0f, smoothstep(shadow.depthSelection.z, shadow.depthSelection.w, depth));
        }
        float nearVisibility = shadow_layer(nearPosition, nearUV, nearSlope, shadow.parameters, shadowMap, 0);
        return mix(nearVisibility, farVisibility, smoothstep(shadow.depthSelection.x, shadow.depthSelection.y, depth));
    }
    float z = abs(nearPosition.z * 2.0f - 1.0f);
    float edge = max(max(abs(nearPosition.x), abs(nearPosition.y)), z);
    if (edge <= 0.75f) return shadow_layer(nearPosition, nearUV, nearSlope, shadow.parameters, shadowMap, 0);
    float farVisibility = shadow_layer(farPosition, farUV, farSlope, shadow.farParameters, shadowMap, 1);
    if (edge >= 0.95f) return farVisibility;
    float nearVisibility = shadow_layer(nearPosition, nearUV, nearSlope, shadow.parameters, shadowMap, 0);
    return mix(nearVisibility, farVisibility, smoothstep(0.75f, 0.95f, edge));
}

// Generic snapshot fragment slot 2. The header holds count, atmosphere flag,
// surface wetness and water reflection flag. Each selected emitter occupies four float4s.
// Interpolate the eye-relative position to limit roundoff
// in the local light subtraction.
static float3 snapshot_radiance(constant float4 *emitter, float3 eye, float3 relative, thread float3 &toward) {
    float3 delta = (emitter[0].xyz - eye) - relative;
    float d2 = dot(delta, delta);
    float r2 = emitter[0].w * emitter[0].w;
    toward = float3(0.0f);
    // No incident direction exists at the exact apex.
    if (d2 <= 0.0f || d2 >= r2) return float3(0);
    toward = delta * rsqrt(d2);
    float fade = saturate(1.0f - d2 / r2);
    float attenuation = fade * fade / (1.0f + d2);
    float outer = emitter[2].w;
    if (outer >= 0.0f) {
        float cosine = dot(-toward, normalize(emitter[2].xyz));
        attenuation *= smoothstep(outer, emitter[3].x, cosine);
    }
    return emitter[1].rgb * (emitter[1].w * attenuation);
}

// Finite receiver-to-emitter segment against explicitly opted-in opaque boxes.
// Origins inside a proxy and intersections within 1 mm of either endpoint
// are ignored to avoid self-shadowing. No soft or transparent shadow is implied.
static bool snapshot_local_blocked(constant float4 *environment, constant float4 *emitter,
                                   float3 eye, float3 relative) {
    uint flags = uint(environment[0].y);
    if ((flags & 4096u) == 0u) return false;
    float3 delta = (emitter[0].xyz - eye) - relative;
    float distance = length(delta);
    if (distance <= 0.002f) return false;
    float bias = 0.001f / distance;
    uint lights = min(uint(environment[0].x), 32u);
    uint panels = min((flags >> 2) & 15u, 12u);
    uint count = min((flags >> 6) & 31u, 16u);
    uint start = 2u + 4u * lights + 2u * panels;
    if (count == 0u) return false;
    uint mask = uint(environment[start + 1u].w) & ((1u << count) - 1u);
    while (mask != 0u) {
        uint i = ctz(mask);
        mask &= mask - 1u;
        constant float4 *box = environment + start + 2u * i;
        float3 lo = (box[0].xyz - eye) - relative;
        float3 hi = (box[1].xyz - eye) - relative;
        if (all(lo <= 0.0f) && all(hi >= 0.0f)) continue;
        float enter = 0.0f, leave = 1.0f;
        bool hit = true;
        for (uint axis = 0; axis < 3; ++axis) {
            if (abs(delta[axis]) < 1e-8f) {
                if (lo[axis] >= 0.0f || hi[axis] <= 0.0f) { hit = false; break; }
            } else {
                float a = lo[axis] / delta[axis], b = hi[axis] / delta[axis];
                enter = max(enter, min(a, b));
                leave = min(leave, max(a, b));
            }
        }
        if (hit && enter > bias && enter < 1.0f - bias && leave > enter) return true;
    }
    return false;
}

static float3 snapshot_haze(float3 lit, float meters, constant float4 *environment) {
    if (environment && (uint(environment[0].y) & 3u) != 0u) {
        float extinction = environment[1].w;
        if (extinction == 0.0f) return lit;
        return mix(environment[1].rgb, lit, exp(-extinction * meters));
    }
    return mix(lit, float3(0.53f, 0.65f, 0.68f), smoothstep(28.0f, 122.0f, meters));
}

static float4 shade_street(Varying in, constant Camera &camera, bool hdr, float3 sampledColor,
                           float sunVisibility, constant float4 *environment = nullptr,
                           bool filterGrain = false) {
    const float3 light = directionalLightDirection(camera, float3(-0.64, 0.74, 0.33));
    const float3 lightRadiance = directionalLightRadiance(camera, float3(1.0f));
    float3 n = normalize(in.normal);
    float diffuse = max(0.0, dot(n, light));
    float noise = fract(sin(dot(floor(in.grainXZ * 120.0), float2(17.331, 89.137))) * 4317.15);
    float grain = in.material < 1.5 ? mix(0.87, 1.10, noise) : 1.0;
    // A mip-filtered color map can still shimmer when the synthetic grain
    // beneath it is subpixel. Converge to the mean of its uniform distribution.
    // Street cameras opt in through the spare Z lane. Snapshot cameras
    // leave it zero and keep their existing environment policy.
    if ((filterGrain || camera.textureFootprintScale.z > 0.5f) && in.material < 1.5f) {
        float2 footprint = fwidth(in.grainXZ * 120.f);
        grain = mix(grain, 0.985f, smoothstep(0.5f, 1.f, max(footprint.x, footprint.y)));
    }
    float3 base = in.color.rgb * sampledColor * grain;
    if (environment) base *= 1.0f - 0.3f * environment[0].z * saturate(n.y);
    float3 v = normalize(environment && environment[0].x > 0 ? -in.eyeRelative : camera.eye.xyz - in.world);
    float specular = pow(max(0.0, dot(n, normalize(light + v))), 34.0);
    float3 lit = base * 0.40
        + base * (0.67 * diffuse * sunVisibility) * lightRadiance
        + float3(0.96,0.79,0.66)*specular*(in.material == 3.0 ? 0.30 : 0.038) * lightRadiance * sunVisibility;
    if (in.material == 4.0) { lit = base * 0.85 + float3(0.03,0.065,0.10) * pow(1.0 - abs(dot(n,v)), 2.0); }
    if (in.material == 5.0) { lit = base * (hdr ? 2.0 : 1.0); }
    if (camera.lightColorIntensity.w > 0 && all(in.world.xz >= camera.lightRegion.xy)
        && all(in.world.xz <= camera.lightRegion.zw) && in.material < 4.0) {
        float3 toLight = camera.lightPositionRange.xyz - in.world;
        float distanceSquared = max(dot(toLight, toLight), 0.0001f);
        float rangeSquared = camera.lightPositionRange.w * camera.lightPositionRange.w;
        float lobe = max(0.0f, dot(n, toLight * rsqrt(distanceSquared)));
        float fade = saturate(1.0f - distanceSquared / rangeSquared);
        float attenuation = fade * fade / (1.0f + distanceSquared);
        lit += base * camera.lightColorIntensity.rgb * (camera.lightColorIntensity.w * lobe * attenuation);
    }
    if (environment) {
        uint count = min(uint(environment[0].x), 32u);
        for (uint i = 0; i < count; ++i) {
            float3 toward;
            constant float4 *emitter = environment + 2 + 4 * i;
            float3 radiance = snapshot_radiance(emitter, camera.eye.xyz, in.eyeRelative, toward);
            if (any(radiance > 0.0f) && snapshot_local_blocked(environment, emitter, camera.eye.xyz, in.eyeRelative))
                radiance = float3(0);
            lit += base * radiance * saturate(dot(n, toward));
        }
    }
    return float4(snapshot_haze(lit, distance(in.world, camera.eye.xyz), environment), 1.0f);
}

fragment float4 street_fragment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]]) {
    return shade_street(in, camera, false, float3(1), 1.0f);
}

fragment float4 street_fragment_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]]) {
    return shade_street(in, camera, true, float3(1), 1.0f);
}


fragment float4 street_fragment_textured(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                         texture2d<float> baseColor [[texture(0)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_street(in, camera, false, baseColor.sample(uvSampler, in.uv).rgb, 1.0f);
}

fragment float4 street_fragment_textured_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                             texture2d<float> baseColor [[texture(0)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_street(in, camera, true, baseColor.sample(uvSampler, in.uv).rgb, 1.0f);
}

fragment float4 street_snapshot_fragment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                         constant float4 *environment [[buffer(2)]]) {
    return shade_street(in, camera, false, float3(1), 1.0f, environment);
}

fragment float4 street_snapshot_fragment_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                             constant float4 *environment [[buffer(2)]]) {
    return shade_street(in, camera, true, float3(1), 1.0f, environment);
}

// Generic scene snapshots bind their versioned material-texture sampler so the
// albedo-only path uses the same mip filtering policy as mapped materials.
fragment float4 street_snapshot_fragment_textured(
        Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]],
        texture2d<float> baseColor [[texture(0)]], sampler materialSampler [[sampler(0)]]) {
    return shade_street(in, camera, false, baseColor.sample(materialSampler, in.uv).rgb, 1.0f, environment,
                        (uint(environment[0].y) & 2048u) != 0);
}
fragment float4 street_snapshot_fragment_textured_hdr(
        Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]],
        texture2d<float> baseColor [[texture(0)]], sampler materialSampler [[sampler(0)]]) {
    return shade_street(in, camera, true, baseColor.sample(materialSampler, in.uv).rgb, 1.0f, environment,
                        (uint(environment[0].y) & 2048u) != 0);
}

#else
namespace aegis {
#endif
// Pre-integrated cosine response for the opted-in convex skin patch.
// Only the diffuse term spreads. Specular remains local to the surface.
static float3 skin_irradiance(constant float4 *profile, float cosine) {
    float coord = clamp(64.0f + 64.0f * sign(cosine) * sqrt(abs(cosine)), 0.0f, 128.0f);
    uint row = min(uint(coord), 127u);
    return mix(profile[row].xyz, profile[row + 1].xyz, coord - float(row));
}

// Experimental opaque direct-light metallic–roughness reference. Base color is
// linear at this point (the sRGB texture format decodes it on sampling).
static float3 material_direct(float3 n, float3 v, float3 l, float3 base, float metallic, float roughness,
                              constant float4 *diffusion = nullptr, float dielectricF0 = 0.04f) {
    const float pi = 3.14159265358979323846f;
    float nl = saturate(dot(n, l));
    float nv = saturate(dot(n, v));
    float3 sum = l + v;
    float h2 = dot(sum, sum);
    if ((!diffusion && nl <= 0.0f) || nv <= 0.0f || h2 < 1e-8f) return float3(0.0f);
    float3 h = sum * rsqrt(h2);
    float nh = saturate(dot(n, h));
    float vh = saturate(dot(v, h));
    float alpha = roughness * roughness;
    float a2 = alpha * alpha;
    float d = nh * nh * (a2 - 1.0f) + 1.0f;
    float distribution = a2 / max(pi * d * d, 1e-12f);
    float gl = nl + sqrt(a2 + (1.0f - a2) * nl * nl);
    float gv = nv + sqrt(a2 + (1.0f - a2) * nv * nv);
    float visibility = 1.0f / max(gl * gv, 1e-8f);
    float3 f0 = mix(float3(dielectricF0), base, metallic);
    float grazing = pow(1.0f - vh, 5.0f);
    float3 fresnel = f0 + (1.0f - f0) * grazing;
    float3 diffuse = (1.0f - fresnel) * ((1.0f - metallic) / pi) * base;
    if (diffusion) {
        return diffuse * skin_irradiance(diffusion, dot(n, l)) + fresnel * (distribution * visibility) * nl;
    }
    return (diffuse + fresnel * (distribution * visibility)) * nl;
}

// Opaque glTF clearcoat approximation. Without clearcoatNormalTexture the
// coat uses the interpolated mesh normal, independently of a base normal map.
static float3 clearcoat_over_direct(float3 under, float3 coatNormal, float3 v, float3 l,
                                    float2 clearcoat) {
    float factor = saturate(clearcoat.x);
    if (factor <= 0.0f) return under;
    float nv = saturate(dot(coatNormal, v));
    float clearcoatFresnel = 0.04f + 0.96f * pow(1.0f - nv, 5.0f);
    float3 attenuated = under * (1.0f - factor * clearcoatFresnel);
    float nl = saturate(dot(coatNormal, l));
    float3 sum = l + v;
    float h2 = dot(sum, sum);
    // The base may have an authored normal that still receives this light.
    // A back-facing or degenerate coat has no top lobe, but still attenuates it.
    if (nl <= 0.0f || nv <= 0.0f || h2 < 1e-8f) return attenuated;

    const float pi = 3.14159265358979323846f;
    float3 h = sum * rsqrt(h2);
    float nh = saturate(dot(coatNormal, h));
    float roughness = clamp(clearcoat.y, 0.05f, 1.0f);
    float alpha = roughness * roughness;
    float alphaSquared = alpha * alpha;
    float denominator = nh * nh * (alphaSquared - 1.0f) + 1.0f;
    float distribution = alphaSquared / max(pi * denominator * denominator, 1e-12f);
    float gl = nl + sqrt(alphaSquared + (1.0f - alphaSquared) * nl * nl);
    float gv = nv + sqrt(alphaSquared + (1.0f - alphaSquared) * nv * nv);
    float visibility = 1.0f / max(gl * gv, 1e-8f);
    float3 coating = float3(distribution * visibility * clearcoatFresnel * nl);
    // Match the glTF layering operator: the factor weights one coat layer,
    // preserving a linear transition from bare to fully coated material.
    return attenuated + factor * coating;
}

// The two-color sky has no prefiltered environment chain. This roughness blend
// is a bounded reflection approximation, not a split-sum or arbitrary-HDR IBL.
static float3 clearcoat_over_environment(float3 under, float3 n, float3 v,
                                         float3 upper, float3 lower, float2 clearcoat,
                                         float integratedCoat = -1.f) {
    float factor = saturate(clearcoat.x);
    if (factor <= 0.0f) return under;
    float nv = saturate(dot(n, v));
    float fresnel = integratedCoat >= 0.f ? integratedCoat : 0.04f + 0.96f * pow(1.0f - nv, 5.0f);
    float3 mean = (upper + lower) * 0.5f;
    float3 reflected = reflect(-v, n);
    float3 mirrorRadiance = mean + (upper - lower) * (reflected.y * 0.5f);
    float roughness = clamp(clearcoat.y, 0.05f, 1.0f);
    float3 coating = mix(mirrorRadiance, mean, roughness * roughness);
    float weight = factor * fresnel;
    return under * (1.0f - weight) + coating * weight;
}

// A caller with a calibrated dielectric can integrate its specular lobe
// over the sky. All other materials retain the existing grazing response.
static float3 sky_reflectance(float3 base, float metallic, float nv, float integrated) {
    if (integrated >= 0.f) return float3(integrated);
    float3 f0 = mix(float3(0.04f), base, metallic);
    return f0 + (1.0f - f0) * pow(1.0f - nv, 5.0f);
}

// Analytic linear sky gradient. Diffuse is the cosine-weighted integral of
// that gradient; specular is a bounded roughness blend, not split-sum IBL.
static float3 material_environment(float3 n, float3 v, float3 base, float metallic, float roughness,
                                   float3 upper, float3 lower, float integrated = -1.f) {
    float nv = saturate(dot(n, v));
    if (nv <= 0.0f && integrated < 0.f) return float3(0.0f);
    float3 mean = (upper + lower) * 0.5f;
    float3 diffuseIrradiance = mean + (upper - lower) * (n.y / 3.0f);
    float3 reflected = reflect(-v, n);
    float3 mirrorRadiance = mean + (upper - lower) * (reflected.y * 0.5f);
    float3 filtered = mix(mirrorRadiance, diffuseIrradiance, roughness * roughness);
    float3 fresnel = sky_reflectance(base, metallic, nv, integrated);
    return diffuseIrradiance * base * (1.0f - metallic) * (1.0f - fresnel) + filtered * fresnel;
}

// Air/water interface. Use the existing GGX specular term with no diffuse
// component and transmit only the unreflected portion through both interfaces.
static float water_fresnel(float cosine) {
    return 0.0204f + 0.9796f * pow(1.0f - cosine, 5.0f);
}

// Approximate reflection of a finite rectangular emitter in its local xy plane.
// Smooth the projected footprint by the roughness of the reflecting surface.
static float reflected_panel(float3 p, float3 ray, float2 halfSize, float roughness) {
    if (!all(isfinite(p)) || !all(isfinite(ray)) || !all(isfinite(halfSize))
        || !isfinite(roughness) || roughness < 0 || any(halfSize <= 0) || abs(ray.z) < 1e-5f) return 0;
    float t = -p.z / ray.z;
    if (t <= 0) return 0;
    float2 q = abs(p.xy+t*ray.xy);
    float width = max(0.005f, t*roughness*roughness);
    float2 contribution = 1-smoothstep(halfSize-width,halfSize+width,q);
    return contribution.x * contribution.y;
}

static float3 surface_direct(float3 n, float3 v, float3 l, float3 base,
                             float metallic, float roughness, float coverage,
                             float3 clearcoatNormal, float2 clearcoat,
                             constant float4 *diffusion = nullptr, float panelFilm = -1.0f) {
    float3 substrate = material_direct(n, v, l, base, metallic, roughness, diffusion);
    if (coverage > 0.0f) {
        float transmission = (1.0f - water_fresnel(saturate(dot(n, v))))
                           * (1.0f - water_fresnel(saturate(dot(n, l))));
        float3 film = panelFilm >= 0.0f ? float3(panelFilm)
            : material_direct(n, v, l, float3(0.0204f), 1.0f, mix(0.38f, 0.22f, coverage));
        substrate = mix(substrate, substrate * transmission + film, coverage);
    }
    return clearcoat_over_direct(substrate, clearcoatNormal, v, l, clearcoat);
}

static float glass_fresnel(float cosine) {
    if (!isfinite(cosine)) return 0;
    return 0.04f + 0.96f * powr(1.0f - saturate(abs(cosine)), 5.0f);
}

// Premultiplied, scene-linear sheet. Parallel interfaces and neutral
// absorption only. Blend one / oneMinusSourceAlpha against opaque depth.
// Ray and box in receiver-relative metres. Fade the projected silhouette
// by the apparent source radius. Keep the legacy hard path for unlit skies.
static float proxy_coverage(float3 lo, float3 hi, float3 ray, float3 inv,
                            bool3 parallel, float radius) {
    if (any(parallel & ((lo > 0) | (hi < 0)))) return 0.f;
    float3 t0 = select(min(lo*inv, hi*inv), float3(-1e30f), parallel);
    float3 t1 = select(max(lo*inv, hi*inv), float3(1e30f), parallel);
    float enter = max(t0.x, max(t0.y, t0.z));
    float leave = min(t1.x, min(t1.y, t1.z));
    if (enter <= 0.f || leave <= enter) return 0.f;
    float cover = smoothstep(0.f, 0.008f + enter*0.006f, leave-enter);
    if (radius <= 0.f) return cover;
    // Three pairs of parallel edges bound the projected box. Ignore an
    // edge family that projects to a point along an axis-aligned ray.
    float3 extent = (hi-lo)*0.5f;
    float3 d = abs(ray);
    float3 span = extent.yzx*d.zxy + extent.zxy*d.yzx;
    float3 distance = span - abs(cross((lo+hi)*0.5f, ray));
    float3 length2 = d.yzx*d.yzx + d.zxy*d.zxy;
    float3 inset = select(distance*rsqrt(max(length2,1e-8f)), float3(1e8f), length2 < 1e-8f);
    return cover * smoothstep(0.f, max(0.002f, enter*radius), min(inset.x,min(inset.y,inset.z)));
}

static float4 pane(float3 reflection, float cosine, float absorption) {
    if (!all(isfinite(reflection)) || !isfinite(cosine) || !isfinite(absorption)) return 0;
    float f = glass_fresnel(cosine);
    float film = 2*f / (1+f);
    return float4(clamp(reflection,0.0f,65504.0f)*film, film+(1-film)*saturate(absorption));
}

#ifndef AEGIS_SURFACE_LIBRARY
struct SheetVertex {
    float4 position [[position]];
    float3 relative;
};

vertex SheetVertex street_glass_vertex(uint id [[vertex_id]], uint index [[instance_id]],
        constant float4 *sheet [[buffer(0)]], constant Camera &camera [[buffer(2)]]) {
    const float2 corners[6] = {{0,0},{1,0},{1,1},{0,0},{1,1},{0,1}};
    float2 uv = corners[id];
    if (sheet[0].w > 0) {
        float span = 0.5f * (1.f - sheet[0].w);
        uv.x = uv.x * span + (index == 0 ? 0.f : 1.f - span);
    }
    float3 p = float3(mix(sheet[0].xy, sheet[1].xy, uv), sheet[0].z);
    return {camera.viewProjection * float4(p,1), p - camera.eye.xyz};
}

static float3 reflected_glazing(float3 relative, float3 ray, float3 incident,
                                constant Camera &camera, constant float4 *environment) {
    uint count = min(uint(environment[0].x), 32u);
    uint flags = uint(environment[0].y);
    if ((flags & 2048u) != 0) {
        // The same filtered blocker list used by opaque receivers also
        // shelters reflected sky. Keep direct emitter highlights separate.
        uint panels = min((flags >> 2) & 15u, 12u);
        uint start = 2 + 4*count + 2*panels;
        uint boxes = min((flags >> 6) & 31u, 16u);
        float3 origin = camera.eye.xyz + relative;
        bool3 parallel = abs(ray) < 1e-7f;
        float3 inv = 1.f / select(ray, float3(1.f), parallel);
        float cover = 0.f;
        for (uint i = 0; i < boxes; ++i) {
            float3 lo = environment[start+2*i].xyz - origin;
            float3 hi = environment[start+2*i+1].xyz - origin;
            cover = max(cover, proxy_coverage(lo,hi,ray,inv,parallel,0.028f));
        }
        // Only the lit +Z side of a diffuse panel can replace reflected sky.
        if (ray.z < -1e-5f) {
            for (uint i = 0; i < panels; ++i) {
                float4 panel = environment[2 + 4*count + 2*i];
                float4 radiance = environment[3 + 4*count + 2*i];
                float3 fromPanel = relative - (panel.xyz - camera.eye.xyz);
                float weight = reflected_panel(fromPanel, ray, float2(panel.w, radiance.w), 0.11f);
                incident = mix(incident, radiance.rgb, weight);
            }
        }
        incident *= 1.f - 0.78f*cover;
    }
    for (uint i = 0; i < count; ++i) {
        constant float4 *light = environment + 2 + 4*i;
        if (light[3].y <= 0) continue;
        float3 p = relative - (light[0].xyz - camera.eye.xyz);
        float fade = saturate(1.f - dot(p,p)/(light[0].w*light[0].w));
        bool horizontal = light[3].w > 0;
        float hit = reflected_panel(horizontal ? p.xzy : p, horizontal ? ray.xzy : ray,
                                    light[3].yz, 0.11f);
        incident += light[1].rgb * (light[1].w * fade * fade * hit);
    }
    return incident;
}

fragment float4 street_glass_fragment(SheetVertex in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *sheet [[buffer(1)]], constant float4 *environment [[buffer(2)]]) {
    float3 ray = normalize(in.relative) * float3(1,1,-1);
    float3 incident = mix(sheet[3].rgb, sheet[2].rgb, smoothstep(-0.15f,0.22f,ray.y));
    return pane(reflected_glazing(in.relative, ray, incident, camera, environment), ray.z, sheet[1].w);
}

// A single outward-facing shell, viewed from outside. Only the near interface
// contributes. pane() already accounts for both interfaces of the thin film.
fragment float4 street_snapshot_fragment_shell(Varying in [[stage_in]],
        constant Camera &camera [[buffer(0)]], constant float &absorption [[buffer(1)]],
        constant float4 *environment [[buffer(2)]]) {
    float3 v = normalize(-in.eyeRelative);
    float3 n = normalize(in.normal);
    float cosine = dot(n,v);
    if (!(cosine > 0.0f)) discard_fragment();
    float3 ray = reflect(-v,n);
    uint flags = uint(environment[0].y);
    float3 incident = in.color.rgb;
    if (flags & 2048u) {
        uint start = 2 + 4*min(uint(environment[0].x),32u)
                   + 2*(min((flags >> 2) & 15u,12u) + min((flags >> 6) & 31u,16u));
        incident = mix(environment[start+1].rgb, environment[start].rgb,
                       smoothstep(-0.15f,0.22f,ray.y));
    }
    return pane(reflected_glazing(in.eyeRelative, ray, incident, camera, environment), cosine, absorption);
}
#endif

// Irradiance from a bounded rectangular emitter along +Z in local space.
// Project onto the opening and attenuate by the two facing cosines.
static float3 opening_irradiance(float3 p, float3 n, float2 extent, float3 light) {
    if (!all(isfinite(p)) || !all(isfinite(n)) || !all(isfinite(light)) ||
        !all(isfinite(extent)) || any(extent<=0.f) || any(extent>128.f) || p.z>=0.f) return 0;
    float3 ray=float3(clamp(p.xy,-extent,extent),0)-p;
    float d2=dot(ray,ray), area=4.f*extent.x*extent.y;
    float nn=dot(n,n);
    if (!isfinite(d2) || !isfinite(nn) || nn<1.e-10f || d2<1.e-10f) return 0;
    ray*=rsqrt(d2);
    float weight=saturate(dot(ray,n*rsqrt(nn)))*ray.z*area/(area+M_PI_F*d2);
    return clamp(light,0.f,65504.f)*weight;
}

#ifdef AEGIS_SURFACE_LIBRARY
// The caller supplies unit vectors and finite scene-linear reflectance.
// Coverage represents an air/water interface, independent of substrate roughness.
struct Surface {
    float3 base;
    float metal;
    float roughness;
    float water;
    float brush;
};

static Surface surface(float3 base, float metallic, float roughness,
                       float water = 0, float brush = 0) {
    if (!all(isfinite(base)) || !all(isfinite(float4(metallic,roughness,water,brush))))
        return {float3(0), 0, 1, 0, 0};
    return {saturate(base), saturate(metallic), clamp(roughness, 0.075f, 1.0f),
            saturate(water), clamp(brush, 0.0f, 0.9f)};
}

// Rigid orientation from three non-collinear landmarks. A collapsed or
// nonfinite frame returns zero so callers can fall back to a model basis.
static float3x3 landmark_basis(float3 origin, float3 right, float3 above) {
    float3 x=right-origin, y=above-origin;
    float xx=dot(x,x), yy=dot(y,y);
    if (!all(isfinite(float2(xx,yy))) || min(xx,yy)<1.e-10f) return float3x3(0.f);
    x*=rsqrt(xx);
    float3 z=cross(x,y*rsqrt(yy));
    float zz=dot(z,z);
    if (!(zz>1.e-6f)) return float3x3(0.f);
    z*=rsqrt(zz);
    return float3x3(x,cross(z,x),z);
}

// Radial masks in iris radii. Filter the pupil and outer ring over the
// projected pixel footprint. The third channel masks iris pigment.
static float3 iris_weights(float radius, float pupil, float footprint) {
    if (!all(isfinite(float3(radius,pupil,footprint))) || radius<0.f ||
        pupil<=0.f || pupil>=.8f || footprint<0.f) return 0;
    float aa=clamp(footprint*.5f,.015f,.5f);
    float inside=1.f-smoothstep(1.f-aa,1.f+aa,radius);
    float core=1.f-smoothstep(pupil-aa,pupil+aa,radius);
    float ring=smoothstep(.84f-aa,.84f+aa,radius);
    return inside*float3(core,(1.f-core)*ring,(1.f-core)*(1.f-ring));
}

// Two offset longitudinal highlights for a unit strand direction and
// unit half vector. Reversing the UV orientation preserves both lobes.
static float2 fiber_lobes(float axialCosine, float roughness) {
    if (!all(isfinite(float2(axialCosine,roughness))) || abs(axialCosine)>1.001f) return 0;
    float2 width=mix(float2(.055,.15),float2(.24,.37),saturate(roughness));
    float2 d=(abs(axialCosine)-float2(.045,.21))/width;
    return exp2(-d*d);
}

// Cubic point-normal edge evaluated at t=.5. Offset from the linear
// midpoint, in the same space as the posed endpoints. Use zero limit for
// boundaries and split seams. Avoid bending across creases and long edges.
static float3 edge_bulge(float3 edge, float3 a, float3 b, float limit) {
    float len2=dot(edge,edge);
    if (!(limit>0.f) || !isfinite(limit) || !(len2>1e-12f) || !isfinite(len2)
        || !all(isfinite(a)) || !all(isfinite(b)) || dot(a,b)<.25f
        || abs(dot(a,a)-1.f)>.002f || abs(dot(b,b)-1.f)>.002f) return 0;
    float3 delta=(b*dot(edge,b)-a*dot(edge,a))*.125f;
    float d2=dot(delta,delta);
    if (!(d2>1e-16f) || !isfinite(d2)) return 0;
    return delta*min(1.f,min(limit,.12f*sqrt(len2))*rsqrt(d2));
}

// Rotate a joint-local cross section without shrinking its radius at
// partial weights. Use the same rotation for offsets and normals.
static float2x2 weighted_turn(float radians, float weight) {
    if (!isfinite(radians) || !isfinite(weight) || abs(radians)>M_PI_F)
        return float2x2(1.f);
    float a = radians*saturate(weight);
    float c = cos(a), s = sin(a);
    return float2x2(float2(c,s),float2(-s,c));
}

// Unit-integral wrapped cosine per channel over the full sphere, relative
// to Lambert. A local diffuse approximation only. Visibility stays external.
static float3 diffuse_wrap_rgb(float cosine, float3 width) {
    if (!isfinite(cosine) || !all(isfinite(width))) return 0;
    width = saturate(width);
    return max(0.f,clamp(cosine,-1.f,1.f)+width)/((1.f+width)*(1.f+width));
}

// Linear diffuse response for a skin, fabric and ordinary material blend.
// RGB multiplies direct irradiance. W mixes a grazing fibre tint into
// the fabric albedo under both direct and indirect light. Apply visibility
// separately and keep specular on the geometric lighting hemisphere.
static float4 layered_diffuse(float nl, float nv, float2 weights, float wetness) {
    if (!isfinite(nl) || !isfinite(nv) || !all(isfinite(weights)) || !isfinite(wetness)) return 0;
    weights=saturate(weights);
    weights/=max(1.f,weights.x+weights.y);
    float3 direct=mix(float3(saturate(nl)),diffuse_wrap_rgb(nl,float3(.43,.25,.16)),weights.x);
    float edge=1.f-saturate(nv);
    float sheen=weights.y*edge*edge*edge*(1.f-.8f*saturate(wetness));
    return float4(direct,sheen);
}

// Henyey-Greenstein forward lobe, relative to the isotropic phase function.
// Both directions point away from the receiver. Limit the peak for real-time
// undersampled light sources (g <= .75 gives a maximum relative gain of 28).
static float aerosol_phase(float cosine, float g) {
    if (!isfinite(cosine) || !isfinite(g)) return 1.f;
    g=clamp(g,0.f,.75f);
    float d=1.f+g*g-2.f*g*clamp(cosine,-1.f,1.f);
    return (1.f-g*g)*rsqrt(d)/d;
}

// Three cloud strata from base to top. Integrate the optical thickness
// of each slice along the view. Direct light travels down from the top,
// so each midpoint sees half its own thickness and all material above it.
// RGB = weights for background, diffuse sky and direct solar radiance.
static float3 cloud_weights(float3 verticalDepth, float viewUp, float sunUp) {
    if (!all(isfinite(verticalDepth)) || !isfinite(viewUp) || !isfinite(sunUp) ||
        any(verticalDepth<0.f) || viewUp<=0.f) return float3(1,0,0);
    float3 depth=min(verticalDepth,16.f);
    float3 through=exp(-depth/clamp(viewUp,.08f,1.f));
    float3 prefix=float3(1,through.x,through.x*through.y);
    float3 incident=.5f*depth+float3(depth.y+depth.z,depth.z,0);
    float3 direct=exp(-incident/clamp(sunUp,.06f,1.f));
    float t=prefix.z*through.z;
    float lit=dot(prefix*(1.f-through),direct)*smoothstep(0.f,.06f,sunUp);
    return float3(t,1.f-t,lit);
}

// One-way Beer transmission from a horizontal bed through water to air.
// Apply Snell's law before measuring the optical path, avoiding a singular
// path at grazing angles. Extinction is linear RGB per metre. The caller
// supplies bed and bulk colours and handles surface Fresnel separately.
static float3 water_transmission(float depth, float viewCosine, float3 extinction) {
    if (!isfinite(depth) || !isfinite(viewCosine) || !all(isfinite(extinction)) ||
        depth<=0.f || any(extinction<0.f)) return float3(1);
    float c=saturate(viewCosine);
    float path=min(depth,1.e4f)*rsqrt(1.f-(1.f-c*c)*.5625f);
    return exp(-path*min(extinction,1.e3f));
}

// Restore part of the radius lost when two sampled limb offsets blend.
// Keep the sampled direction. Opposed offsets can cancel, so fade the
// correction near zero and bound the gain even at full weight.
static float3 radial_corrective(float3 a, float3 b, float t, float limit) {
    if (!all(isfinite(a)) || !all(isfinite(b)) || !isfinite(t) ||
        !isfinite(limit) || limit<=0 || t<=0 || t>=1) return 0;
    float3 v=mix(a,b,t);
    float r=length(v), goal=mix(length(a),length(b),t);
    if (!isfinite(r) || !isfinite(goal) || r<1e-6f) return 0;
    return v*clamp((goal-r)/r,0.f,min(.35f,limit/r));
}

// Interpolate normalized GGX distributions before Fresnel and masking.
// The two lobes share a normal and a visibility approximation.
static float layered_ggx(float nh, float2 roughness, float weight) {
    if (!isfinite(nh) || !all(isfinite(roughness)) || !isfinite(weight) || nh<=0) return 0;
    float2 r=clamp(roughness,.12f,1.f);
    float2 a2=r*r*r*r;
    float n2=saturate(nh)*saturate(nh);
    float2 d=(1.f-n2)+a2*n2;
    float2 lobes=a2/(M_PI_F*d*d);
    return mix(lobes.x,lobes.y,saturate(weight));
}

// Energy-preserving blend of a central diffuse sample and its spatial
// neighbours. The caller must reject taps outside the surface chart.
static float3 diffuse_spread(float3 centre, float3 mean, float3 fraction) {
    if (!all(isfinite(centre))) return 0;
    if (!all(isfinite(mean)) || !all(isfinite(fraction))) return centre;
    return mix(centre,mean,saturate(fraction));
}

// Offset on a recessed plane in tangent space, relative to viewing the
// plane without its dielectric cover. Depth and offset share units.
static float2 covered_plane_shift(float3 view, float ior, float depth) {
    if (!all(isfinite(view)) || !isfinite(ior) || !isfinite(depth) ||
        abs(dot(view,view)-1.f)>.002f || view.z<=0 || ior<=1 || ior>2.5f ||
        depth<=0 || depth>.02f) return 0;
    float3 transmitted=refract(-view,float3(0,0,1),1.f/ior);
    float2 delta=view.xy/max(.2f,view.z)+transmitted.xy/max(.2f,-transmitted.z);
    return delta*(depth/max(1.f,length(delta)));
}

// Offset a section along its outward normal projected perpendicular to
// the posed bone. Leave end caps alone and preserve axial length.
static float3 section_offset(float3 normal, float3 bone, float metres) {
    if (!all(isfinite(normal)) || !all(isfinite(bone)) || !isfinite(metres)) return 0;
    float n2=dot(normal,normal), b2=dot(bone,bone);
    if (!(n2>1.e-8f && n2<1.e6f && b2>1.e-8f && b2<1.e6f)) return 0;
    float3 axis=bone*rsqrt(b2);
    return (normal-axis*dot(axis,normal))*rsqrt(n2)*clamp(metres,-.05f,.05f);
}

// Angular coverage of a round emitter in a reflection. Half angles are
// in radians. A finite soft edge keeps highlights stable during motion.
static float reflected_disc(float alignment, float radius, float feather) {
    if (!isfinite(alignment) || !isfinite(radius) || !isfinite(feather) ||
        radius<.001f || radius>1.5f || feather<=0.f) return 0;
    float w=clamp(feather,.001f,radius);
    return smoothstep(cos(radius+w),cos(radius-w),alignment);
}

// Elbow or knee offset relative to the root. Use a pole chosen from
// the incoming pose to keep the bend side stable. Zero w means fallback.
static float4 limb_joint(float3 end, float3 pole, float2 lengths) {
    if (!all(isfinite(end)) || !all(isfinite(pole)) || !all(isfinite(lengths)) ||
        any(lengths<.001f) || any(lengths>10.f)) return 0;
    float d=length(end);
    if (!(d>.0001f) || d>lengths.x+lengths.y || d<abs(lengths.x-lengths.y)) return 0;
    float3 axis=end/d;
    float3 side=pole-dot(pole,axis)*axis;
    float r=length(side);
    if (!(r>.0001f) || !isfinite(r)) return 0;
    float x=(d*d+lengths.x*lengths.x-lengths.y*lengths.y)/(2.f*d);
    float y=sqrt(max(0.f,lengths.x*lengths.x-x*x));
    return float4(axis*x+side*(y/r),1);
}

// Bend a strip around the local X axis. Coordinates are (radial offset,
// distance along the strip). Preserve the tangential tail after maxAngle.
static float3 arc_wrap(float2 local, float radius, float maxAngle) {
    if (!all(isfinite(float4(local,radius,maxAngle))) || radius < .001f ||
        maxAngle <= 0 || maxAngle > M_PI_F || local.x <= -radius || local.y <= 0)
        return float3(local,0);
    float angle = min(maxAngle,local.y/radius);
    float2 axis = float2(cos(angle),sin(angle));
    float tail = max(0.f,local.y-radius*angle);
    return float3((radius+local.x)*axis - float2(radius,0) + tail*float2(-axis.y,axis.x),angle);
}

// Warm diffuse wrap for thin regions. The color is a response fraction,
// not a calibrated skin profile or a thickness estimate.
static float3 thin_wrap(float cosine, float strength) {
    if (!isfinite(cosine) || !isfinite(strength)) return 0;
    float3 width = float3(.52,.27,.13)*saturate(strength);
    return saturate((cosine+width)/(1+width));
}

// Fraction of an isotropic point emitter intercepted by a small receiver.
// The caller supplies visibility and a finite emitter radius in metres.
static float3 patch_incident(float3 delta, float3 unitNormal, float3 intensity,
                             float radius, float visibility) {
    float d2 = dot(delta,delta);
    if (!isfinite(d2) || d2 < 1e-8f || !all(isfinite(unitNormal)) ||
        !all(isfinite(intensity)) || !isfinite(visibility) || !(radius>=.01f && radius<=1000)) return 0;
    return saturate(dot(unitNormal,delta*rsqrt(d2))) * saturate(visibility)
        * max(intensity,0.f) / (d2+radius*radius);
}

// Two independent HDR samples at opposite subpixel shifts. Restrict to
// stationary cameras and reject changes larger than the local contrast gate.
static float4 stationary_pair(float4 now, float4 prior) {
    if (!all(isfinite(now)) || !all(isfinite(prior))) return now;
    float3 error = abs(now.rgb-prior.rgb)/(.035f+abs(now.rgb));
    float confidence = 1-smoothstep(.16f,.45f,max(error.x,max(error.y,error.z)));
    return float4(mix(now.rgb,prior.rgb,.5f*confidence),now.a);
}

// A decoded OpenGL normal on a planar surface. Axes follow increasing U
// and decreasing image row respectively. Invalid frames retain the face.
static float3 planar_normal(float3 face, float3 u, float3 up, float3 detail) {
    float len = dot(face,face);
    if (!isfinite(len) || len < 1e-8f) return float3(0,1,0);
    float3 n = face * rsqrt(len);
    float3 t = u - n*dot(n,u);
    float tt = dot(t,t);
    if (!isfinite(tt) || tt < 1e-8f || !all(isfinite(detail)) || detail.z <= 0 ||
        any(abs(detail)>1.f)) return n;
    t *= rsqrt(tt);
    float3 b = cross(n,t);
    float handed = dot(b,up);
    if (!isfinite(handed) || abs(handed)<1e-4f) return n;
    return normalize(t*detail.x + b*(sign(handed)*detail.y) + n*max(.001f,detail.z));
}

// First exit from a local reflection proxy. xyz is the hit, w is validity.
// Parallel rays ignore the corresponding slab, even on its boundary.
static float4 interior_exit(float3 p, float3 ray, float3 lo, float3 hi) {
    if (!all(isfinite(p)) || !all(isfinite(ray)) || !all(isfinite(lo)) ||
        !all(isfinite(hi)) || any(lo>=hi) || any(p<lo) || any(p>hi)) return 0;
    float scale = max(abs(ray.x),max(abs(ray.y),abs(ray.z)));
    if (scale < 1e-8f) return 0;
    float3 dir = ray / scale;
    bool3 parallel = dir == 0;
    float3 delta = select(lo,hi,dir>0) - p;
    float3 distances = select(delta/select(dir,float3(1),parallel),float3(INFINITY),parallel);
    float t = min(distances.x,min(distances.y,distances.z));
    float3 hit = p + t*dir;
    if (!all(isfinite(hit))) return 0;
    return float4(clamp(hit,lo,hi),1);
}

// Mean density along a straight segment in an exponential layer.
// Order endpoints to avoid overflow looking downhill. Heights are metres
// above the layer floor, with constant density below it.
static float layer_density(float2 heights, float scaleHeight) {
    if (!all(isfinite(heights)) || !isfinite(scaleHeight) || scaleHeight<.01f) return 0;
    float lo=min(heights.x,heights.y), hi=max(heights.x,heights.y);
    if (hi<=0.f) return 1.f;
    float d=(hi-max(lo,0.f))/scaleHeight;
    float mean=exp(-max(lo,0.f)/scaleHeight)*(d<.001f ? 1.f-.5f*d : (1.f-exp(-d))/d);
    if (lo>=0.f) return mean;
    float scale=max(-lo,hi);
    float below=-lo/scale;
    return mix(mean,1.f,below/(hi/scale+below));
}

// Normalized water fill on a height field. Returns wet substrate and
// standing coverage. Filter width is in height units, not world metres.
static float2 rain_fill(float supply, float height, float drain, float width) {
    if (!all(isfinite(float4(supply,height,drain,width))) || width < 0.f) return 0;
    float wet = saturate(supply) * (1.f-saturate(drain));
    float w = clamp(width,.005f,.5f);
    float pool = smoothstep(-w,w,wet-saturate(height));
    return float2(wet,pool*smoothstep(0.f,.18f,wet));
}

// Analytic Beer-Lambert opacity through a local mist volume. Density is
// 1-r²/R² inside the sphere and zero outside. Both ends of the visible
// segment are in metres relative to its centre. Extinction is per metre.
static float mist_opacity(float3 eyeRelative, float3 surfaceRelative,
                          float radius, float extinction) {
    if (!all(isfinite(eyeRelative)) || !all(isfinite(surfaceRelative)) ||
        !isfinite(radius) || !isfinite(extinction) || extinction<=0.f ||
        radius<.01f || radius>1.e4f ||
        any(abs(eyeRelative)>1.e6f) || any(abs(surfaceRelative)>1.e6f)) return 0;
    float3 ray = surfaceRelative-eyeRelative;
    float distanceM = length(ray);
    if (distanceM<1.e-5f) return 0;
    float3 direction = ray/distanceM;
    float centre = -dot(eyeRelative,direction);
    float3 offset = eyeRelative+centre*direction;
    float peak = 1.f-dot(offset,offset)/(radius*radius);
    if (peak<=0.f) return 0;
    float chord = sqrt(peak);
    float lo = max(-chord,-centre/radius);
    float hi = min(chord,(distanceM-centre)/radius);
    if (hi<=lo) return 0;
    // Exact integral of the quadratic on the clipped chord.
    float depth = radius*(hi-lo)*(peak-(hi*hi+hi*lo+lo*lo)/3.f);
    return saturate(1.f-exp(-min(extinction,1.e4f)*max(0.f,depth)));
}

// Decay a known water supply after rain ends. Shelter intercepts the
// source before drainage. The caller owns time and the initial reservoir.
static float2 drained_film(float supply, float height, float shelter,
                           float drain, float width, float dryHalfLives) {
    if (!all(isfinite(float3(supply,shelter,dryHalfLives))) || dryHalfLives<0.f) return 0;
    float remaining = saturate(supply)*(1.f-saturate(shelter))*exp2(-min(128.f,dryHalfLives));
    return rain_fill(remaining,height,drain,width);
}

// Apply water loading to an existing rooted bending field in the XZ plane.
// Wet foliage loses up to a third of its lateral motion and sags at the tip.
static float3 wet_branch(float2 dryOffset, float fraction, float wetness, float sagMeters) {
    if (!all(isfinite(dryOffset)) || !all(isfinite(float3(fraction,wetness,sagMeters))) ||
        fraction<=0.f || sagMeters<0.f) return 0;
    float t=saturate(fraction), w=saturate(wetness);
    float2 bend=clamp(dryOffset,-1.f,1.f)*(1.f-w/3.f);
    return float3(bend.x,-min(sagMeters,1.f)*t*t*w,bend.y);
}

// Hemispherical occlusion by an opaque sphere with uniform diffuse radiance.
// xyz = bounce and w = open fraction. Centre is relative to the receiver.
// The projected cap is approximate where it crosses the tangent plane.
static float4 diffuse_blocker(float3 normal, float3 centre, float radius, float3 radiance) {
    float4 open = float4(0,0,0,1);
    if (!all(isfinite(normal)) || !all(isfinite(centre)) || !all(isfinite(radiance)) ||
        !isfinite(radius) || radius<=0.f || radius>1.e6f) return open;
    float nn=dot(normal,normal), dd=dot(centre,centre);
    if (!isfinite(nn) || !isfinite(dd) || min(nn,dd)<1.e-10f) return open;
    float cosine=saturate(dot(normal*rsqrt(nn),centre*rsqrt(dd)));
    float covered=cosine*saturate(radius*radius/dd);
    return float4(clamp(radiance,0.f,65504.f)*covered,1.f-covered);
}

// Blend linear reflectance and squared microfacet widths. Return perceptual
// roughness in w, suitable for the existing metallic-roughness path.
static float4 deposit_layer(float4 base, float4 layer, float coverage,
                            float wet, float wetRoughness) {
    if (!all(isfinite(base)) || !all(isfinite(layer)) ||
        !all(isfinite(float3(coverage,wet,wetRoughness)))) return float4(0,0,0,1);
    base=saturate(base);
    layer=saturate(layer);
    float f=saturate(coverage), water=saturate(wet);
    float width=mix(base.w*base.w,layer.w*layer.w,f);
    float wr=clamp(wetRoughness,.04f,1.f);
    return float4(mix(base.xyz,layer.xyz,f)*(1.f-.28f*water),
                  max(.04f,sqrt(mix(width,wr*wr,water))));
}

// Surface gradient from height differences per screen pixel. Clamp the
// perturbation at grazing angles and preserve a valid normal on UV collapse.
static float3 height_normal(float3 normal, float3 dx, float3 dy, float2 dh) {
    float nn=dot(normal,normal);
    if (!isfinite(nn) || nn<1.e-10f) return float3(0,1,0);
    float3 n=normal*rsqrt(nn);
    float3 a=cross(dy,n), b=cross(n,dx);
    float det=dot(dx,a);
    if (!isfinite(det) || abs(det)<1.e-10f || !all(isfinite(dh))) return n;
    float3 slope=(dh.x*a+dh.y*b)/det;
    float ss=dot(slope,slope);
    if (!isfinite(ss)) return n;
    return normalize(n-slope*rsqrt(max(1.f,ss)));
}

// Bounded warp-aligned half-vector lobe. Direction vectors point away
// from the surface. The caller supplies irradiance and its material tint.
static float fiber_lobe(float3 n, float3 warp, float3 light, float3 view,
                        float roughAcross, float roughAlong) {
    float3 lengths = float3(dot(n,n), dot(light,light), dot(view,view));
    if (!all(isfinite(lengths)) || any(lengths < 1.e-8f) ||
        !isfinite(roughAcross) || !isfinite(roughAlong)) return 0;
    float3 inv = rsqrt(lengths);
    n *= inv.x;
    light *= inv.y;
    view *= inv.z;
    float nl = dot(n,light);
    if (nl <= 0 || dot(n,view) <= 0) return 0;
    float3 tangent = warp - n*dot(warp,n);
    float tt = dot(tangent,tangent);
    float3 h = view + light;
    float hh = dot(h,h);
    if (!isfinite(tt) || tt < 1.e-8f || hh < 1.e-8f) return 0;
    tangent *= rsqrt(tt);
    h *= rsqrt(hh);
    float2 slope = float2(dot(h,cross(n,tangent)),dot(h,tangent)) /
                   (max(.001f,dot(h,n))*clamp(float2(roughAcross,roughAlong),.06f,1.f));
    float falloff = 1.f + dot(slope,slope);
    return saturate(nl)/(falloff*falloff);
}

// Evaluate a six-lobe diffuse probe in world axes. Squared direction
// cosines form a partition of unity, including across sign changes.
static float3 ambient_cube(float3 n, float3 px, float3 nx, float3 py,
                           float3 ny, float3 pz, float3 nz) {
    float nn=dot(n,n);
    if (!isfinite(nn) || nn<1.e-10f) return 0;
    float3 w=n*n/nn;
    float3 x=n.x<0 ? nx:px, y=n.y<0 ? ny:py, z=n.z<0 ? nz:pz;
    if (!all(isfinite(x)) || !all(isfinite(y)) || !all(isfinite(z))) return 0;
    return clamp(x,0.f,65504.f)*w.x + clamp(y,0.f,65504.f)*w.y + clamp(z,0.f,65504.f)*w.z;
}

// Receiver-local ray and rectangle in the z=0 plane. Return centred signed
// UV, travel in metres and a hit bit. Reject back-facing and parallel rays.
static float4 panel_hit(float3 p, float3 ray, float2 halfSize, float limit) {
    float rr=dot(ray,ray);
    if (!all(isfinite(p)) || !isfinite(rr) || rr<1.e-10f || p.z<=0.f ||
        !all(isfinite(halfSize)) || any(halfSize<.0001f) ||
        !isfinite(limit) || limit<=0.f || limit>1.e6f) return 0;
    ray*=rsqrt(rr);
    if (ray.z>=-.0001f) return 0;
    float t=-p.z/ray.z;
    if (t>limit) return 0;
    float2 uv=(p.xy+ray.xy*t)/halfSize;
    if (any(abs(uv)>1.f)) return 0;
    return float4(uv,t,1);
}

// Apply an EV offset followed by a continuous highlight shoulder. Scaling
// all channels by one factor preserves chromaticity in linear display RGB.
static float3 expose_sdr(float3 rgb, float stops, float knee) {
    if (!all(isfinite(rgb)) || !isfinite(stops) || !isfinite(knee)) return 0;
    rgb=clamp(rgb,0.f,65504.f)*exp2(clamp(stops,-12.f,12.f));
    float peak=max(rgb.x,max(rgb.y,rgb.z));
    knee=clamp(knee,.05f,.95f);
    if (peak<=knee) return rgb;
    float excess=peak-knee;
    return rgb*((knee+(1.f-knee)*excess/(1.f-knee+excess))/peak);
}

// Analytic single wave gradient, band limited over a pixel footprint.
// Wave vector is radians/metre, phase is radians and amplitude metres.
static float2 wave_gradient(float2 p, float2 k, float phase, float amplitude, float footprint) {
    if (!all(isfinite(p)) || !all(isfinite(k)) || !isfinite(phase) ||
        !isfinite(amplitude) || !isfinite(footprint) || footprint<0.f ||
        any(abs(k)>128.f) || abs(amplitude)>10.f || any(abs(p)>1.e6f) || abs(phase)>1.e6f) return 0;
    float visible=1.f-smoothstep(1.f,M_PI_F,length(k)*min(footprint,1.e6f));
    return amplitude*k*cos(dot(p,k)+phase)*visible;
}

// Hemispherical diffuse irradiance above a Lambertian ground plane.
// Blocked sky contributes no energy. Ground input already includes illumination.
static float3 hemisphere_diffuse(float normalY, float skyVisibility, float3 sky, float3 ground) {
    if (!isfinite(normalY) || !isfinite(skyVisibility) || !all(isfinite(sky)) ||
        !all(isfinite(ground))) return 0;
    float up=saturate(.5f+.5f*normalY);
    return mix(clamp(ground,0.f,65504.f),clamp(sky,0.f,65504.f)*saturate(skyVisibility),up);
}

// Cantilever-like bending with a fixed root and a bounded tip displacement.
static float2 wind_offset(float2 tip, float fraction, float phase) {
    if (!all(isfinite(tip)) || !isfinite(fraction) || !isfinite(phase) || abs(phase)>1.e7f) return 0;
    float t=saturate(fraction);
    return clamp(tip,-1.f,1.f)*t*t*(.65f*sin(phase)+.35f*sin(phase*2.f));
}

// Fraction of a pixel below a water level, in common height units.
// A dry surface stays dry even where the depression bottoms out.
static float film_coverage(float level, float floorHeight, float footprint) {
    if (!isfinite(level) || !isfinite(floorHeight) || !isfinite(footprint) ||
        level<=0.f || floorHeight<0.f || footprint<0.f) return 0.f;
    float w=clamp(footprint,1.e-5f,1.f);
    return smoothstep(-w,w,level-floorHeight)*smoothstep(0.f,w,level);
}

// Gradient of a fading, expanding drop ring in a tangent plane. The caller
// supplies a local offset in metres, normalized age and pixel footprint.
static float2 drop_slope(float2 delta, float age, float footprint) {
    if (!all(isfinite(delta)) || !isfinite(age) || age<=0.f || age>=1.f ||
        !isfinite(footprint) || footprint<0.f || footprint>=.055f) return 0;
    float d=length(delta);
    if (!(d>.00001f && d<.23f)) return 0;
    float x=(d-.18f*age)/.021f;
    float strength=sin(M_PI_F*age)*(1.f-smoothstep(.009f,.055f,footprint));
    return delta/d*(.13f*strength*x*exp(-x*x));
}

// Diffuse sky visibility above a straight, infinitely long obstruction.
// Projected solid angle on a horizontal receiver, with a clear opposite side.
static float edge_sky(float distanceToEdge, float height) {
    if (!isfinite(distanceToEdge) || !isfinite(height) || distanceToEdge<0.f || height<=0.f) return 1.f;
    float2 scaled=float2(distanceToEdge,height)/max(distanceToEdge,height);
    return .5f+.5f*normalize(scaled).x;
}


// Metre-space tiles. x = ceramic coverage, yz = tangent-space normal slopes.
// Band-limit the joint and fade the bevel below its projected pixel width.
static float3 tile_relief(float2 metres, float2 pitch, float2 footprint, float joint, float bevel) {
    if (!all(isfinite(float4(metres,pitch))) || !all(isfinite(float4(footprint,joint,bevel))) ||
        any(pitch < .001f) || joint <= 0 || bevel <= 0 || joint+bevel >= .5f*min(pitch.x,pitch.y))
        return float3(1,0,0);
    float2 uv = metres / pitch;
    if (!all(isfinite(uv))) return float3(1,0,0);
    float2 f = fract(uv);
    float2 edge = min(f,1-f)*pitch;
    float2 aa = max(abs(footprint),.00001f);
    float2 face = smoothstep(joint-aa*.5f,joint+aa*.5f,edge);
    float2 slope = (1-smoothstep(joint,joint+bevel,edge))*sign(f-.5f);
    float2 resolve = 1-smoothstep(pitch*.07f,pitch*.4f,aa);
    face = mix(1-2*joint/pitch,face,resolve);
    return float3(face.x*face.y,slope*face*resolve*.35f);
}

// Diffuse return from a uniformly lit circular patch. Approximate its
// projected solid angle at the receiver. Visibility is supplied by the caller.
static float3 patch_return(float3 toPatch, float3 normal, float3 patchNormal, float radius,
                           float3 incident, float3 reflectance, float visibility) {
    float d2 = dot(toPatch,toPatch);
    if (!isfinite(d2) || d2 < 1e-8f || !(radius > 0 && radius <= 1000) ||
        !all(isfinite(normal)) || !all(isfinite(patchNormal)) || !all(isfinite(incident)) ||
        !all(isfinite(reflectance)) || !isfinite(visibility)) return 0;
    float3 l = toPatch * rsqrt(d2);
    float coupling = saturate(dot(normal,l))*saturate(-dot(patchNormal,l));
    return max(incident,0.f)*saturate(reflectance)*(saturate(visibility)*coupling*
        (radius*radius/(radius*radius+d2)));
}

// Fraction blocked along the segment from a receiver to a finite light.
// Sphere proxy, with penumbra growing as the receiver separates from it.
static float sphere_shadow(float3 toLight, float lightRadius, float3 toBlocker, float radius) {
    float d2 = dot(toLight,toLight);
    if (!isfinite(d2) || d2 < 1e-8f || !all(isfinite(toBlocker)) ||
        !(radius > 0 && radius <= 1000) || !(lightRadius >= 0 && lightRadius <= 1000)) return 0;
    float t = dot(toBlocker,toLight)/d2;
    if (!(t > 0 && t < 1)) return 0;
    float blur = max(.0001f,t*lightRadius);
    float coverage = 1-smoothstep(radius-blur,radius+blur,length(toBlocker-t*toLight));
    return coverage * min(1.f,radius*radius/(blur*blur));
}

// Near-normal transmission through a dielectric sheet with absorption.
// The caller supplies reflected and transmitted radiances in linear space.
static float3 sheet_radiance(float3 reflected, float3 through, float3 absorption,
                             float thickness, float cosine, float ior) {
    if (!all(isfinite(reflected)) || !all(isfinite(through)) || !all(isfinite(absorption)) ||
        !(ior >= 1 && ior <= 3) || !(thickness >= 0 && thickness <= 10) || !isfinite(cosine)) return 0;
    float r = (ior-1)/(ior+1);
    float c = saturate(abs(cosine));
    float fresnel = ior == 1.f ? 0.f : r*r + (1-r*r)*powr(1-c,5.f);
    float optical = thickness/ sqrt(max(.001f,1-(1-c*c)/(ior*ior)));
    return mix(through*exp(-max(absorption,0.f)*optical),reflected,fresnel);
}

// Anisotropic GGX for a dry conductor. A degenerate tangent returns to the
// regular material path. Stretching one axis contracts the other.
static float3 direct(Surface s, float3 n, float3 v, float3 l, float3 grain = float3(0)) {
    if (!all(isfinite(n)) || !all(isfinite(v)) || !all(isfinite(l))) return 0;
    if (!all(isfinite(grain))) grain = 0;
    float3 t = grain - n * dot(grain, n);
    float tt = dot(t,t);
    if (s.brush <= 0 || s.metal < 1 || s.water > 0 || tt < 1e-6f)
        return surface_direct(n, v, l, s.base, s.metal, s.roughness, s.water, n, float2(0));
    float nl = saturate(dot(n,l)), nv = saturate(dot(n,v));
    if (nl <= 0 || nv <= 0 || length_squared(l+v) < 1e-8f) return 0;
    t *= rsqrt(tt);
    float3 b = cross(n,t), h = normalize(l+v);
    float stretch = sqrt(1.0f - 0.9f*s.brush);
    float2 alpha = s.roughness*s.roughness * float2(stretch, 1.0f/stretch);
    float2 slope = float2(dot(t,h),dot(b,h))/alpha;
    float d = dot(slope,slope) + dot(h,n)*dot(h,n);
    float distribution = 1.0f / (M_PI_F * alpha.x*alpha.y * d*d);
    float2 al = alpha * float2(dot(t,l),dot(b,l));
    float2 av = alpha * float2(dot(t,v),dot(b,v));
    float visibility = 1.0f / max((nl+sqrt(nl*nl+dot(al,al))) * (nv+sqrt(nv*nv+dot(av,av))),1e-8f);
    float3 fresnel = s.base + (1-s.base) * powr(1-saturate(dot(v,h)),5.0f);
    return fresnel * (nl * distribution * visibility);
}

// Single representative direction for a finite diffuser. The caller owns
// attenuation and radiance. Angular width broadens the isotropic GGX lobe.
static float3 diffuser_direct(float3 base, float metal, float roughness, float dielectricF0,
                              float3 n, float3 v, float3 l, float radiusOverDistance) {
    if (!all(isfinite(float4(metal, roughness, dielectricF0, radiusOverDistance))) ||
        !all(isfinite(n)) || !all(isfinite(v)) || !all(isfinite(l)) ||
        !all(isfinite(base)) || radiusOverDistance < 0) return 0;
    float r = clamp(roughness, 0.075f, 1.0f);
    float spread = sqrt(min(1.0f, r*r + radiusOverDistance));
    return material_direct(n, v, l, saturate(base), saturate(metal),
                           spread, nullptr, saturate(dielectricF0));
}

// One-sided, uniformly emitting narrow strip. Offsets are receiver-relative
// metres. Supply unit receiver, view and emitter directions and a perpendicular
// half-axis. Multiply by scene-linear on-axis intensity integrated over length.
// Four normalized Gauss-Legendre weights keep total power fixed as length varies.
static float3 strip_direct(float3 base, float metal, float roughness, float dielectricF0,
                           float3 n, float3 v, float3 center, float3 halfAxis,
                           float3 facing, float radius) {
    if (!all(isfinite(center)) || !all(isfinite(halfAxis)) || !all(isfinite(facing)) ||
        !all(isfinite(n)) || !all(isfinite(v)) || !all(isfinite(base)) ||
        !all(isfinite(float4(metal, roughness, dielectricF0, radius))) ||
        radius < 0.001f || dot(halfAxis, halfAxis) < 1e-8f) return 0;
    constexpr float nodes[] = {-0.86113631f, -0.33998104f, 0.33998104f, 0.86113631f};
    constexpr float weights[] = {0.17392742f, 0.32607258f, 0.32607258f, 0.17392742f};
    // Parameterize the segment by angle about the receiver. For axial
    // offset x and softened perpendicular distance h, x = h*tan(theta)
    // cancels the inverse square term: dx/(h*h+x*x) = dtheta/h.
    float span = length(halfAxis);
    if (!isfinite(span)) return 0;
    float3 axis = halfAxis / span;
    float along = dot(center,axis);
    float3 perpendicular = center - along*axis;
    float h = sqrt(dot(perpendicular,perpendicular) + radius*radius);
    if (!isfinite(h) || !isfinite(along)) return 0;
    float low = atan2(along-span,h), high = atan2(along+span,h);
    // Keep spatial quadrature when subtracting distant angles loses precision.
    bool angular = high-low > 0.001f;
    float scale = 0.5f*(high-low)/(span*h);
    float3 result = 0;
    for (int j = 0; j < 4; ++j) {
        float3 delta = center + halfAxis * nodes[j];
        if (angular) {
            float theta = mix(low,high,0.5f*(nodes[j]+1.0f));
            delta = perpendicular + axis * clamp(h*tan(theta), along-span, along+span);
        }
        float d2 = dot(delta, delta);
        if (d2 < 1e-8f || !isfinite(d2)) continue;
        float inv = rsqrt(d2);
        float3 l = delta * inv;
        float projected = saturate(-dot(facing, l));
        if (projected <= 0 || dot(n,l) <= 0) continue;
        float3 brdf = diffuser_direct(base, metal, roughness, dielectricF0, n, v, l, radius*inv);
        float attenuation = angular ? scale : 1.0f/(d2 + radius*radius);
        result += brdf * (weights[j] * projected * attenuation);
    }
    return result;
}

static float3 indirect(Surface s, float3 n, float3 v, float3 upper, float3 lower) {
    if (!all(isfinite(n)) || !all(isfinite(v)) || !all(isfinite(upper)) || !all(isfinite(lower))) return 0;
    return material_environment(n, v, s.base, s.metal, s.roughness, upper, lower);
}

// Visibility between a receiver and an emitter across a local z=0 opening.
// The center is the origin and halfSize contains the positive half extents.
// The penumbra shrinks as the receiver approaches the opening.
static float aperture(float3 receiver, float3 emitter, float2 halfSize, float radius) {
    if (!all(isfinite(receiver)) || !all(isfinite(emitter)) || !all(isfinite(halfSize))
        || !isfinite(radius) || radius < 0 || any(halfSize <= 0) || receiver.z * emitter.z > 0) return 0;
    float dz = receiver.z - emitter.z;
    if (abs(dz) < 1e-6f) return 0;
    float t = saturate(receiver.z / dz);
    float2 distance = halfSize - abs(mix(receiver.xy,emitter.xy,t));
    float feather = max(0.001f,t * radius);
    float2 transmission = smoothstep(-feather,feather,distance);
    return transmission.x * transmission.y;
}

static float3 planar_film(float3 under, float3 reflected, float cosine, float coverage) {
    if (!all(isfinite(under))) return 0;
    if (!all(isfinite(reflected)) || !isfinite(cosine) || !isfinite(coverage)) return under;
    return mix(under, max(reflected,0.0f), saturate(coverage)*water_fresnel(saturate(cosine)));
}

// Visibility lost under a projected segment. Endpoints follow the
// animated object. A lifted contact is weaker and spreads over more ground.
static float ground_contact(float3 receiver, float3 a, float3 b, float radius, float reach) {
    if (!(radius>0.f && radius<=64.f && reach>0.f && reach<=64.f)) return 0.f;
    float3 start=a-receiver, span=b-a;
    if (!all(isfinite(start)) || !all(isfinite(span))) return 0.f;
    float t=saturate(-dot(start.xz,span.xz)/max(dot(span.xz,span.xz),1.e-8f));
    float3 delta=start+span*t;
    float h=abs(delta.y)/reach;
    float size=radius*(1.f+h);
    float coverage=1.f-smoothstep(0.f,size*size,dot(delta.xz,delta.xz));
    return coverage*(1.f-smoothstep(0.f,1.f,h));
}

// Two adjacent irradiance samples along a row. Fade the local solution
// into its environment as confidence drops at the influence boundary.
static float3 probe_pair(float3 environment, float3 a, float3 b, float fraction, float confidence) {
    if (!all(isfinite(environment))) return 0.f;
    if (!all(isfinite(a)) || !all(isfinite(b)) || !all(isfinite(float2(fraction,confidence))))
        return environment;
    return mix(environment,max(float3(0),mix(a,b,smoothstep(0.f,1.f,fraction))),saturate(confidence));
}

// Confidence for a planar sample in a hybrid reflection. Coordinates are
// normalized to the capture, height error and tolerance are in metres.
static float planar_weight(float2 uv, float error, float tolerance, float roughness) {
    if (!all(isfinite(float4(uv,error,roughness))) || !isfinite(tolerance) || tolerance<=0.f) return 0.f;
    float2 edge=min(uv,1.f-uv);
    return smoothstep(0.f,.045f,min(edge.x,edge.y))
           *(1.f-smoothstep(0.f,tolerance,abs(error)))*(1.f-smoothstep(.12f,.58f,roughness));
}

// Exposure compensation against a scene calibrated at referenceEV100.
// Keep the result in stops until the caller chooses an output transfer.
static float camera_stops(float aperture, float seconds, float iso, float referenceEV100) {
    if (!all(isfinite(float4(aperture,seconds,iso,referenceEV100))) ||
        aperture<=0.f || seconds<=0.f || iso<=0.f) return 0.f;
    float ev=2.f*log2(aperture)-log2(seconds)-log2(iso/100.f);
    return clamp(referenceEV100-ev,-12.f,12.f);
}

} // namespace aegis
#else
// L2 real spherical harmonics contain cosine-convolved diffuse irradiance
// divided by pi. The bounded nine float4 coefficients follow emitters, panels,
// blockers and optional sky endpoints in the generic snapshot environment.
static float3 diffuse_probe_radiance(float3 n, constant float4 *coefficients) {
    float x = n.x, y = n.y, z = n.z;
    float basis[9] = {
        0.2820947918f,
        0.4886025119f * y,
        0.4886025119f * z,
        0.4886025119f * x,
        1.0925484306f * x * y,
        1.0925484306f * y * z,
        0.3153915653f * (3.0f * z * z - 1.0f),
        1.0925484306f * x * z,
        0.5462742153f * (x * x - y * y)
    };
    float3 result = float3(0.0f);
    for (uint i = 0; i < 9; ++i) result += coefficients[i].rgb * basis[i];
    return max(result, float3(0.0f));
}

// A response is already integrated with the metal's Fresnel term. Replace
// just the original substrate sky, before blockers, wet cover and direct lights.
// The host validates the complete 5x5 payload before setting the flag.
static bool apply_specular_response(constant float4 *grid, float3 base, float roughness,
                                    float3 n, float3 v, thread float3 &lit) {
    float nv = dot(n, v);
    if (!(nv > 0.1f) || roughness < 0.05f || abs(roughness - grid[0].w) > 1e-5f ||
        any(abs(base - grid[3].xyz) > 1e-5f) || any(abs(n - grid[0].xyz) > 1e-5f))
        return false;
    float2 slope = float2(dot(v, grid[1].xyz), dot(v, grid[2].xyz)) / nv;
    float2 uv = (slope - grid[4].xy) * float2(grid[1].w, grid[2].w);
    float edge = max(abs(uv.x), abs(uv.y));
    if (!(edge < 1.f)) return false;

    float2 cell = clamp(2.f * uv + 2.f, 0.f, 4.f);
    uint2 i = min(uint2(cell), uint2(3));
    float2 t = cell - float2(i);
    constant float4 *a = grid + 5 + 5 * i.y + i.x;
    float3 response = mix(mix(a[0].xyz, a[1].xyz, t.x),
                          mix(a[5].xyz, a[6].xyz, t.x), t.y);
    lit = mix(response, lit, smoothstep(0.75f, 1.f, edge));
    return true;
}

static float4 shade_material_normal(Varying in, constant Camera &camera, float2 factors,
                                    float3 sampledColor, float3 n, float sunVisibility,
                                    float3 upper, float3 lower, bool hasEnvironment,
                                    constant float4 *environment = nullptr,
                                    float3 emissiveFactor = float3(0.0f),
                                    float2 clearcoat = float2(0.0f),
                                    constant float4 *diffusion = nullptr,
                                    float wetnessMask = 1.0f, bool applyAtmosphere = true,
                                    thread float *sceneSunVisibility = nullptr,
                                    float2 integratedSky = float2(-1.f),
                                    float ambientVisibility = 1.f,
                                    float4 localHorizon = float4(0)) {
    // Extra optical lobes share the scene blockers with the substrate.
    // Keep this factor separate from the posed character's own shadow.
    if (sceneSunVisibility) *sceneSunVisibility = 1;
    float normalLengthSquared = dot(in.normal, in.normal);
    float3 clearcoatNormal = normalLengthSquared > 1e-8f
        ? in.normal * rsqrt(normalLengthSquared) : float3(0, 1, 0);
    float3 base = in.color.rgb * sampledColor;
    float metallic = factors.x;
    float coverage = 0.0f;
    // A fitted surface can own its exposure history and compose the
    // remaining optical layers before applying the shared haze once.
    if (environment && applyAtmosphere) {
        float wet = environment[0].z * saturate(n.y);
        if ((uint(environment[0].y) & 3u) == 2u) wet *= wetnessMask;
        base *= 1.0f - 0.3f * wet * (1.0f - metallic);
        coverage = environment[0].w * wet;
        // A distinct top layer replaces the legacy roughness reduction.
        factors.y *= 1.0f - 0.55f * wet * (1.0f - environment[0].w);
    }
    // Avoid a singular delta highlight in this single-sample reference.
    float roughness = max(factors.y, 0.05f);
    float3 toEye = environment && environment[0].x > 0 ? -in.eyeRelative : camera.eye.xyz - in.world;
    float3 v = toEye * rsqrt(max(dot(toEye, toEye), 1e-8f));
    const float3 sun = directionalLightDirection(camera, float3(-0.64f, 0.74f, 0.33f));
    // Snapshot ABI 14. Counts are for visible entries after host-side filtering.
    uint flags = environment ? uint(environment[0].y) : 0u;
    uint boxes = min((flags >> 6) & 31u, 16u);
    uint panels = min((flags >> 2) & 15u, 12u);
    bool skylight = (flags & 2048u) != 0;
    bool diffuseProbe = (flags & 8192u) != 0u;
    // Check orientation before the optional two-sided skylight flip.
    bool frontResponse = (flags & 16384u) != 0u && dot(n, v) > 0.f;
    uint probeOffset = environment
        ? 2u + 4u * min(uint(environment[0].x), 32u) + 2u * (panels + boxes) + (skylight ? 2u : 0u)
        : 2u;
    if (skylight) {
        uint start = 2 + 4 * min(uint(environment[0].x), 32u) + 2 * (panels + boxes);
        // Smooth two-sided sheets can interpolate a normal facing away from the eye.
        if (dot(n, v) < 0.f) n = -n;
        upper = environment[start].rgb;
        lower = environment[start + 1].rgb;
        hasEnvironment = true;
    }
    float3 lit = hasEnvironment ? material_environment(n, v, base, metallic, factors.y, upper, lower, integratedSky.x)
                                : base * (1.0f - metallic) * 0.03f;
    if (diffuseProbe && environment) {
        float3 irradiance = diffuse_probe_radiance(n, environment + probeOffset);
        float nv = saturate(dot(n, v));
        float3 fresnel = sky_reflectance(base, metallic, nv, integratedSky.x);
        float3 diffuse = irradiance * base * (1.0f - metallic) * (1.0f - fresnel);
        if (hasEnvironment) {
            float3 mean = (upper + lower) * 0.5f;
            float3 skyDiffuse = mean + (upper - lower) * (n.y / 3.0f);
            float3 reflected = reflect(-v, n);
            float3 mirrorRadiance = mean + (upper - lower) * (reflected.y * 0.5f);
            float3 filtered = mix(mirrorRadiance, skyDiffuse, factors.y * factors.y);
            lit = diffuse + filtered * fresnel;
        } else {
            lit = diffuse;
        }
    }
    bool usesResponse = false;
    if (environment && frontResponse && metallic == 1.f && diffusion == nullptr) {
        constant float4 *grid = environment + probeOffset + (diffuseProbe ? 9u : 0u);
        // The direct-light regularization floor must not turn a mirror into
        // a matching receiver for a nonzero preintegrated roughness.
        usesResponse = apply_specular_response(grid, base, factors.y, n, v, lit);
    }
    float3 ray = reflect(-v, n);
    float3 reflectedScene = float3(0);
    float skyWeight = 1;
    if (environment) {
        uint offset = 2 + 4 * min(uint(environment[0].x), 32u);
        float3 bounce = float3(0);
        float3 coatRay = reflect(-v, clearcoatNormal);
        for (uint i = 0; i < panels; ++i) {
            float4 geometry = environment[offset + 2*i];
            float4 outgoing = environment[offset + 2*i + 1];
            float3 p = in.eyeRelative - (geometry.xyz - camera.eye.xyz);
            if (p.z <= 0.001f) continue;
            float2 extent = float2(geometry.w, outgoing.w);
            // opening_irradiance uses the opposite local Z convention.
            bounce += opening_irradiance(float3(p.xy,-p.z), float3(n.xy,-n.z), extent, outgoing.rgb);
            // Replace the coat's environment in the reflected solid angle.
            // The Fresnel blend below still controls the total reflected energy.
            if (skylight && clearcoat.x > 0 && coatRay.z < -1e-5f) {
                float hit = reflected_panel(p, coatRay, extent, max(0.05f, clearcoat.y));
                upper = mix(upper, outgoing.rgb, hit);
                lower = mix(lower, outgoing.rgb, hit);
            }
            if (coverage > 0 && ray.z < -1e-5f) {
                float weight = reflected_panel(p, ray, extent, mix(0.28f,0.12f,coverage));
                reflectedScene = mix(reflectedScene, outgoing.rgb, weight);
                skyWeight *= 1.f - weight;
            }
        }
        lit += base * (1.f - metallic) * bounce;
        // Bounded slab intersections in view-local metres. Use a parallel-axis
        // test instead of dividing by zero for an axis-aligned sun.
        bool indirectEnvironment = skylight || diffuseProbe || usesResponse;
        if (boxes > 0 && (indirectEnvironment || dot(n, sun) > 0 || sceneSunVisibility)) {
            float obscurance = 0.f;
            float reflectionOcclusion = 0.f;
            float3 p = in.world + n * 0.004f;
            bool3 parallel = abs(sun) < 1e-7f;
            float3 inv = 1.0f / select(sun, float3(1.0f), parallel);
            offset += 2 * panels;
            for (uint i = 0; i < boxes; ++i) {
                float3 lo = environment[offset + 2*i].xyz - p;
                float3 hi = environment[offset + 2*i + 1].xyz - p;
                if (indirectEnvironment) {
                    // Fade indirect contact at nearby proxies. Ignore a receiver's own
                    // plane and boxes behind it. Max avoids double counting overlaps.
                    float3 nearest = clamp(float3(0), lo, hi);
                    float d2 = dot(nearest, nearest);
                    float facing = saturate(dot(nearest, n) * rsqrt(max(1e-6f, d2)));
                    obscurance = max(obscurance, facing * (1.f - smoothstep(0.f, 0.64f, d2)));
                    // Estimate shelter from an overhead rectangle. Use its shorter span
                    // to avoid treating narrow rails as ceilings. Fade past the eaves.
                    float span = min(hi.x - lo.x, hi.z - lo.z);
                    if (lo.y > 0.f && span > 0.5f) {
                        float edge = max(max(lo.x, -hi.x), max(lo.z, -hi.z));
                        float spread = 0.12f + lo.y * 0.42f;
                        float shelter = (1.f - smoothstep(-spread, spread, edge))
                            * smoothstep(0.5f, 2.5f, span) * span / (span + lo.y);
                        obscurance = max(obscurance, shelter);
                        // Screen-independent sky visibility for glossy coated surfaces.
                        if (clearcoat.x > 0.f && coatRay.y > 0.001f) {
                            float t = lo.y / coatRay.y;
                            float2 q = t * coatRay.xz;
                            float2 outside = max(lo.xz - q, q - hi.xz);
                            float blur = 0.02f + t * clearcoat.y * clearcoat.y;
                            float blocked = 1.f - smoothstep(-blur, blur, max(outside.x, outside.y));
                            reflectionOcclusion = max(reflectionOcclusion, blocked);
                        }
                    }
                }
                float cover = proxy_coverage(lo, hi, sun, inv, parallel, skylight ? 0.015f : 0.f);
                sunVisibility = min(sunVisibility, 1.f - cover);
                if (sceneSunVisibility) *sceneSunVisibility = min(*sceneSunVisibility, 1.f - cover);
            }
            lit *= 1.f - 0.78f * obscurance;
            upper *= 1.f - 0.82f * reflectionOcclusion;
            lower *= 1.f - 0.82f * reflectionOcclusion;
        }
    }
    if (coverage > 0.0f) {
        float nv = saturate(dot(n, v));
        float reflected = coverage * water_fresnel(nv);
        float sky = smoothstep(-0.02f, 0.12f, ray.y);
        lit = mix(lit, environment[1].rgb * (sky * skyWeight) + reflectedScene, reflected);
    }
    if (hasEnvironment) {
        lit = clearcoat_over_environment(lit, clearcoatNormal, v, upper, lower, clearcoat, integratedSky.y);
    } else if (clearcoat.x > 0.0f) {
        float viewFresnel = diffuseProbe && integratedSky.y >= 0.f ? integratedSky.y
            : 0.04f + 0.96f * pow(1.0f - saturate(dot(clearcoatNormal, v)), 5.0f);
        lit *= 1.0f - saturate(clearcoat.x) * viewFresnel;
    }
    // Static cavity coverage belongs to indirect light only. Key, local
    // lights, emission and transmitted light retain their own visibility.
    lit *= ambientVisibility;
    lit += surface_direct(n, v, sun, base, metallic, roughness, coverage, clearcoatNormal, clearcoat, diffusion)
        * directionalLightRadiance(camera, float3(3.0f)) * sunVisibility;
    if (camera.lightColorIntensity.w > 0 && all(in.world.xz >= camera.lightRegion.xy)
        && all(in.world.xz <= camera.lightRegion.zw)) {
        float3 toLight = camera.lightPositionRange.xyz - in.world;
        float distanceSquared = max(dot(toLight, toLight), 0.0001f);
        float rangeSquared = camera.lightPositionRange.w * camera.lightPositionRange.w;
        float fade = saturate(1.0f - distanceSquared / rangeSquared);
        float attenuation = fade * fade / (1.0f + distanceSquared);
        lit += surface_direct(n, v, toLight * rsqrt(distanceSquared), base, metallic, roughness,
                              coverage, clearcoatNormal, clearcoat, diffusion)
            * camera.lightColorIntensity.rgb * (camera.lightColorIntensity.w * attenuation);
    }
    if (environment) {
        uint count = min(uint(environment[0].x), 32u);
        for (uint i = 0; i < count; ++i) {
            float3 toward;
            constant float4 *emitter = environment + 2 + 4 * i;
            float3 radiance = snapshot_radiance(emitter, camera.eye.xyz, in.eyeRelative, toward);
            if (any(radiance > 0.0f) && snapshot_local_blocked(environment, emitter, camera.eye.xyz, in.eyeRelative))
                radiance = float3(0);
            if (any(radiance > 0.0f)) {
                float panelFilm = -1.0f;
                if (coverage > 0 && emitter[3].y > 0) {
                    float3 p = in.eyeRelative - (emitter[0].xyz - camera.eye.xyz);
                    bool horizontal = emitter[3].w > 0;
                    float footprint = reflected_panel(horizontal ? p.xzy : p, horizontal ? ray.xzy : ray,
                                                      emitter[3].yz, mix(0.38f, 0.22f, coverage));
                    // Cancel point falloff for reflected radiance, keeping the range fade.
                    panelFilm = dot(n, toward) > 0 && dot(n, v) > 0
                        ? footprint * water_fresnel(saturate(dot(n, v))) * (1.0f + dot(p, p)) : 0.0f;
                }
                float3 response = surface_direct(n, v, toward, base, metallic, roughness, coverage,
                                                  clearcoatNormal, clearcoat, diffusion, panelFilm);
                float height = localHorizon.w;
                if (height > .035f) {
                    // The pose supplies a camera-independent normal. A
                    // cosine-weighted band covers sin² of its elevation.
                    float elevation = dot(localHorizon.xyz,toward);
                    float visible = smoothstep(-.12f,.12f,elevation-height);
                    // A bake cannot distinguish an open side of a fold.
                    // Give diffuse light a wider penumbra centred at half
                    // the projected coverage. Cap this estimate by both
                    // the unshadowed response and a matte surface.
                    float scattered = smoothstep(0.f,min(1.f,sqrt(2.f)*height),elevation);
                    float3 matte = min(response,base*(saturate(elevation)/M_PI_F));
                    float3 shadow = response*visible + matte*max(0.f,scattered-visible);
                    response = mix(response,shadow,smoothstep(.035f,.14f,height));
                }
                lit += response * radiance;
            }
        }
    }
    float emissionTransmittance = 1.0f - saturate(clearcoat.x)
        * (0.04f + 0.96f * pow(1.0f - saturate(dot(clearcoatNormal, v)), 5.0f));
    lit += emissiveFactor * emissionTransmittance;
    // Keep extreme highlights finite in RGBA16Float.
    if (applyAtmosphere) lit = snapshot_haze(lit, distance(in.world, camera.eye.xyz), environment);
    float3 output = min(lit, float3(65504.0f));
    return float4(output, 1.0f);
}

static float4 shade_material(Varying in, constant Camera &camera, float2 factors, float3 sampledColor,
                             float3 emissiveFactor = float3(0.0f),
                             float2 clearcoat = float2(0.0f)) {
    return shade_material_normal(in, camera, factors, sampledColor, normalize(in.normal), 1.0f,
                                 float3(0), float3(0), false, nullptr, emissiveFactor, clearcoat);
}

fragment float4 street_fragment_material(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                         constant float2 &factors [[buffer(1)]],
                                         constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_material(in, camera, factors, float3(1.0f), emissiveFactor.xyz, clearcoatLayer);
}

fragment float4 street_fragment_material_textured(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                                  constant float2 &factors [[buffer(1)]],
                                                  texture2d<float> baseColor [[texture(0)]],
                                                  constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_material(in, camera, factors, baseColor.sample(uvSampler, in.uv).rgb,
                          emissiveFactor.xyz, clearcoatLayer);
}

fragment float4 street_snapshot_fragment_material(
        Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant float4 *environment [[buffer(2)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_material_normal(in, camera, factors, float3(1), normalize(in.normal), 1.0f,
                                 float3(0), float3(0), false, environment, emissiveFactor.xyz, clearcoatLayer);
}

// Fixed, bounded palette for instanced street surfaces; alpha carries an internal
// group tag and does not affect opaque output. Untagged or disabled groups keep
// their original shader, including the HDR-specific emissive treatment.
struct InstancedMaterialPalette { float4 road; float4 structures; float4 vehicleBody; };

static float3 environment_normal(float3 normal) {
    float lengthSquared = dot(normal, normal);
    return lengthSquared > 1e-8f ? normal * rsqrt(lengthSquared) : float3(0, 1, 0);
}

// Slot 7.w on the skinned probe variants. See StreetMeshSkin.Finish.
enum HumanFinish : uint { Tissue = 1, Cornea, Hair, Textile, Moist };

static float3 surface_direct(float3 n, float3 v, float3 l, float3 base, float metallic, float roughness,
                             constant float4 *diffusion, uint finish, float3 tangent) {
    float3 regular = material_direct(n, v, l, base, metallic, roughness, diffusion);
    if (finish != Hair && finish != Textile) return regular;
    float nl = saturate(dot(n, l));
    float3 halfVector = environment_normal(l + v);
    if (finish == Hair) {
        // V runs along each lock. Shift the longitudinal highlight with
        // its deformed frame. No view-space glitter or time-dependent noise.
        float3 fiber = cross(n, tangent);
        float length2 = dot(fiber, fiber);
        if (length2 < 1e-8f) return regular;
        float along = dot(fiber * rsqrt(length2), halfVector);
        float width = 0.08f + 0.17f * roughness;
        float band = exp(-along * along / (width * width));
        float facing = saturate(dot(n, halfVector));
        return regular * 0.90f + 0.024f * band * facing * nl;
    }
    float fuzz = pow(1.0f - saturate(dot(n, v)), 3.0f) * roughness;
    return regular * (1.0f - 0.12f * fuzz) + 0.12f * sqrt(max(base, 0.0f)) * nl * fuzz;
}

static float4 shade_material_probe(Varying in, constant Camera &camera, float2 factors,
                                   float3 sampledColor, float3 n, float sunVisibility,
                                   constant float4 *coefficients,
                                   float3 emissiveFactor = float3(0.0f),
                                   float2 clearcoat = float2(0.0f),
                                   constant float4 *diffusion = nullptr,
                                   uint finish = 0, float occlusion = 1.0f) {
    float3 base = in.color.rgb * sampledColor;
    float metallic = factors.x;
    float roughness = max(factors.y, 0.05f);
    float3 toEye = camera.eye.xyz - in.world;
    float3 v = toEye * rsqrt(max(dot(toEye, toEye), 1e-8f));
    float normalLengthSquared = dot(in.normal, in.normal);
    float3 clearcoatNormal = normalLengthSquared > 1e-8f
        ? in.normal * rsqrt(normalLengthSquared) : float3(0, 1, 0);
    float nv = saturate(dot(n, v));
    float3 f0 = mix(float3(0.04f), base, metallic);
    float3 fresnel = f0 + (1.0f - f0) * pow(1.0f - nv, 5.0f);
    float clearcoatFresnel = 0.04f + 0.96f * pow(1.0f - saturate(dot(clearcoatNormal, v)), 5.0f);
    float3 lit = diffuse_probe_radiance(n, coefficients) * base * (1.0f - metallic) * (1.0f - fresnel)
        * (1.0f - saturate(clearcoat.x) * clearcoatFresnel);
    if (finish != 0) {
        // Reflected sky/floor contrast only. The probe is already cosine
        // filtered and cannot reproduce sharp images or local occluders.
        float3 reflected = diffuse_probe_radiance(reflect(-v, n), coefficients);
        float coat = saturate(clearcoat.x) * clearcoatFresnel;
        // The cosine probe has no mirror detail. Limit the grazing
        // return to the unresolved smooth fraction to avoid a grey rim
        // on silhouettes and tiny nearly edge-on wisps.
        float smoothFraction = 1.0f - saturate(roughness);
        float3 broad = (f0 + (fresnel - f0) * (smoothFraction * smoothFraction)) * (0.35f + 0.65f * smoothFraction);
        float layer = coat * (1.0f - saturate(clearcoat.y));
        lit = occlusion * (lit + reflected * (broad * (1.0f - coat) + layer));
    }
    const float3 sun = directionalLightDirection(camera, float3(-0.64f, 0.74f, 0.33f));
    lit += clearcoat_over_direct(surface_direct(n, v, sun, base, metallic, roughness, diffusion, finish, in.tangent.xyz),
                                 clearcoatNormal, v, sun, clearcoat)
        * directionalLightRadiance(camera, float3(3.0f)) * sunVisibility;
    if (camera.lightColorIntensity.w > 0 && all(in.world.xz >= camera.lightRegion.xy)
        && all(in.world.xz <= camera.lightRegion.zw)) {
        float3 toLight = camera.lightPositionRange.xyz - in.world;
        float distanceSquared = max(dot(toLight, toLight), 0.0001f);
        float rangeSquared = camera.lightPositionRange.w * camera.lightPositionRange.w;
        float fade = saturate(1.0f - distanceSquared / rangeSquared);
        float attenuation = fade * fade / (1.0f + distanceSquared);
        float3 direction = toLight * rsqrt(distanceSquared);
        lit += clearcoat_over_direct(surface_direct(n, v, direction, base, metallic, roughness, diffusion, finish, in.tangent.xyz),
                                     clearcoatNormal, v, direction, clearcoat)
            * camera.lightColorIntensity.rgb * (camera.lightColorIntensity.w * attenuation);
    }
    lit += emissiveFactor * (1.0f - saturate(clearcoat.x) * clearcoatFresnel);
    float fog = smoothstep(28.0f, 122.0f, distance(in.world, camera.eye.xyz));
    return float4(min(mix(lit, float3(0.53f, 0.65f, 0.68f), fog), float3(65504.0f)), 1.0f);
}

static float3 decode_scaled_tangent_normal(float3 encoded, float scale) {
    float3 local = encoded * 2.0f - 1.0f;
    local.xy *= scale;
    // Divide by the largest component before measuring length. This keeps every finite
    // Float normal scale representable without overflowing the squared length.
    float maximumComponent = max(max(abs(local.x), abs(local.y)), abs(local.z));
    if (!(maximumComponent > 0.0f)) return float3(0, 0, 1);
    local /= maximumComponent;
    float lengthSquared = dot(local, local);
    return lengthSquared > 1e-8f ? local * rsqrt(lengthSquared) : float3(0, 0, 1);
}

// Evaluate the same primitive at symmetric subpixel offsets. This keeps
// the mip footprint local to the surface, including at occluding silhouettes.
struct SkinSurface {
    float4 position [[position]];
    float3 world;
    float3 eyeRelative;
    float2 grainXZ;
    float3 normal;
    float4 color;
    float material;
    interpolant<float2, interpolation::perspective> uv;
    uint surface [[flat]];
    float4 tangent;

    Varying center() const thread {
        return {position, world, eyeRelative, grainXZ, normal, color, material, uv.interpolate_at_center(), surface, tangent};
    }

    float4 gradients() const thread {
        float2 dx = uv.interpolate_at_offset(float2(0.75f, 0.5f)) - uv.interpolate_at_offset(float2(0.25f, 0.5f));
        float2 dy = uv.interpolate_at_offset(float2(0.5f, 0.75f)) - uv.interpolate_at_offset(float2(0.5f, 0.25f));
        float4 delta = 2.0f * float4(dx, dy);
        // A neighbouring sample can cross the perspective singularity on
        // a clipped edge. Bound the footprint at the coarsest mip there.
        return all(isfinite(delta)) ? clamp(delta, -65536.0f, 65536.0f) : float4(1.0f);
    }
};

static float4 sample_mapped(texture2d<float> map, sampler s, float2 uv, thread const float4 *gradients) {
    if (gradients) return map.sample(s, uv, gradient2d(gradients->xy, gradients->zw));
    return map.sample(s, uv);
}

fragment float4 street_snapshot_fragment_material_textured(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]],
        constant float2 &factors [[buffer(1)]], texture2d<float> baseColor [[texture(0)]],
        sampler materialSampler [[sampler(0)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    // Thin overlapping surfaces can have different helper pixels on a
    // repeated camera cut. Measure the UV footprint on this triangle.
    Varying in = surface.center();
    float4 gradients = surface.gradients();
    float3 albedo = sample_mapped(baseColor, materialSampler, in.uv, &gradients).rgb;
    return shade_material_normal(in, camera, factors, albedo,
                                 normalize(in.normal), 1.0f, float3(0), float3(0), false, environment,
                                 emissiveFactor.xyz, clearcoatLayer);
}

fragment float4 street_snapshot_fragment_diffuse_skin(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float2 &factors [[buffer(1)]],
        texture2d<float> baseColor [[texture(0)]], sampler materialSampler [[sampler(0)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]],
        constant float4 *profile [[buffer(9)]]) {
    Varying in = surface.center();
    float4 gradients = surface.gradients();
    float3 albedo = sample_mapped(baseColor, materialSampler, in.uv, &gradients).rgb;
    return shade_material_normal(in, camera, factors, albedo, normalize(in.normal),
                                 1.0f, float3(0), float3(0), false, environment,
                                 emissiveFactor.xyz, clearcoatLayer, profile);
}

// A smooth normal or tangent map on a deformed silhouette can turn away
// while the triangle is still visible. Ease back to that triangle over
// the last quarter of its facing cosine, without adding light.
static float3 visible_skin_normal(float3 n, float3 face, float3 view, float band) {
    float facing = dot(n, view);
    if (facing >= band) return n;
    if (facing <= 0.0f) return face;
    return environment_normal(mix(face, n, smoothstep(0.0f, band, facing)));
}

static float4 shade_mapped_probe(Varying in, constant Camera &camera, constant float4 &factors,
                                 texture2d<float> baseColor, texture2d<float> metallicRoughness,
                                 texture2d<float> normalMap, float sunVisibility,
                                 constant float4 *coefficients,
                                 float3 emissiveFactor = float3(0.0f),
                                 float2 clearcoat = float2(0.0f),
                                 thread const float4 *gradients = nullptr,
                                 constant float4 *diffusion = nullptr, uint finish = 0) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    float4 data = sample_mapped(metallicRoughness, uvSampler, in.uv, gradients);
    float2 sampledFactors = factors.xy * float2(data.b, data.g);
    float3 n = environment_normal(in.normal);
    float2 pigmentUV = in.uv;
    float visibility = 1.0f;
    if (finish != 0) {
        // Bound the angular footprint before sampling fine normal detail.
        // Only smooth the highlight. Keep pigment and coverage gradients.
        float3 dx = dfdx(n), dy = dfdy(n);
        float variance = min(0.035f, 0.075f * (dot(dx,dx) + dot(dy,dy)));
        // A wet corneal layer retains a compact reflection of the key.
        if (finish == Cornea) variance *= 0.25f;
        if (finish == Tissue) visibility = data.r;
        if (finish == Cornea) {
            // Approximate a recessed iris behind the convex clear coat.
            // Offset only pigment. Anchor the limbus to the moving patch.
            float3 u = environment_normal(in.tangent.xyz);
            float3 w = cross(n, u) * sign(in.tangent.w);
            float3 view = environment_normal(-in.eyeRelative);
            float2 radial = 2.0f * in.uv - 1.0f;
            float inset = saturate(1.0f - dot(radial, radial));
            pigmentUV -= 0.090f * inset * float2(dot(view,u), dot(view,w));
            visibility = 0.68f + 0.32f * inset;
        }
        // GGX alpha is roughness squared. Filter its squared width so
        // a subpixel glint broadens instead of blinking on and off.
        float2 alpha = float2(sampledFactors.y, clearcoat.y);
        alpha *= alpha;
        float2 filtered = sqrt(sqrt(min(alpha * alpha + variance, 1.0f)));
        sampledFactors.y = filtered.x;
        clearcoat.y = filtered.y;
    }
    if (factors.z > 0.5f) {
        float3 tangent = in.tangent.xyz - n * dot(n, in.tangent.xyz);
        float t2 = dot(tangent, tangent);
        if (t2 < 1e-8f) {
            float3 axis = abs(n.y) < 0.9f ? float3(0, 1, 0) : float3(1, 0, 0);
            tangent = cross(axis, n);
            t2 = dot(tangent, tangent);
        }
        tangent *= rsqrt(max(t2, 1e-8f));
        float3 bitangent = cross(n, tangent) * (in.tangent.w < 0 ? -1.0f : 1.0f);
        float3 local = decode_scaled_tangent_normal(sample_mapped(normalMap, uvSampler, in.uv, gradients).rgb,
                                                    factors.w);
        float3 mapped = tangent * local.x + bitangent * local.y + n * local.z;
        float mapped2 = dot(mapped, mapped);
        n = mapped2 > 1e-8f ? mapped * rsqrt(mapped2) : n;
    }
    // Only the opted-in skinned pipelines supply explicit UV gradients.
    // Derive the plane before branching on a per-fragment normal so all
    // lanes participate, even at a texture or silhouette edge.
    if (gradients) {
        float3 plane = cross(dfdx(in.eyeRelative), dfdy(in.eyeRelative));
        float area2 = dot(plane, plane);
        if (area2 > 1e-24f && isfinite(area2)) {
            float3 view = environment_normal(-in.eyeRelative);
            float3 face = plane * rsqrt(area2);
            if (dot(face, view) < 0.0f) face = -face;
            float band = 0.25f * dot(face, view);
            if (band > 1e-6f) {
                n = visible_skin_normal(n, face, view, band);
                in.normal = visible_skin_normal(environment_normal(in.normal), face, view, band);
            }
        }
    }
    return shade_material_probe(in, camera, sampledFactors, sample_mapped(baseColor, uvSampler, pigmentUV, gradients).rgb,
                                n, sunVisibility, coefficients, emissiveFactor, clearcoat, diffusion, finish, visibility);
}

static float4 shade_instanced_probe(Varying in, constant Camera &camera,
                                    constant InstancedMaterialPalette &palette, bool hdr, float sunVisibility,
                                    constant float4 *coefficients) {
    float4 selected = float4(0.0f);
    if (in.surface == 2) selected = palette.road;
    else if (in.surface == 3) selected = palette.structures;
    else if (in.surface == 4) selected = palette.vehicleBody;
    if (selected.z > 0.5f) {
        return shade_material_probe(in, camera, selected.xy, float3(1.0f), environment_normal(in.normal),
                                    sunVisibility, coefficients);
    }
    return shade_street(in, camera, hdr, float3(1.0f), sunVisibility);
}

fragment float4 street_fragment_instanced_probe(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant InstancedMaterialPalette &palette [[buffer(1)]], constant float4 *coefficients [[buffer(6)]]) {
    return shade_instanced_probe(in, camera, palette, false, 1.0f, coefficients);
}
fragment float4 street_fragment_instanced_probe_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant InstancedMaterialPalette &palette [[buffer(1)]], constant float4 *coefficients [[buffer(6)]]) {
    return shade_instanced_probe(in, camera, palette, true, 1.0f, coefficients);
}
fragment float4 street_fragment_instanced_shadow_probe(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant InstancedMaterialPalette &palette [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]], constant float4 *coefficients [[buffer(6)]]) {
    return shade_instanced_probe(in, camera, palette, false, shadow_visibility(in.world, shadow, map), coefficients);
}
fragment float4 street_fragment_instanced_shadow_probe_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant InstancedMaterialPalette &palette [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]], constant float4 *coefficients [[buffer(6)]]) {
    return shade_instanced_probe(in, camera, palette, true, shadow_visibility(in.world, shadow, map), coefficients);
}

fragment float4 street_fragment_material_probe(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant float4 *coefficients [[buffer(6)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_material_probe(in, camera, factors, float3(1.0f), environment_normal(in.normal), 1.0f,
                                coefficients, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_probe_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant float4 *coefficients [[buffer(6)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_material_probe(in, camera, factors, float3(1.0f), environment_normal(in.normal), 1.0f,
                                coefficients, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_probe_shadow(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]], constant float4 *coefficients [[buffer(6)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_material_probe(in, camera, factors, float3(1.0f), environment_normal(in.normal),
                                shadow_visibility(in.world, shadow, map), coefficients, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_probe_shadow_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]], constant float4 *coefficients [[buffer(6)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_material_probe(in, camera, factors, float3(1.0f), environment_normal(in.normal),
                                shadow_visibility(in.world, shadow, map), coefficients, emissiveFactor.xyz, clearcoatLayer);
}

fragment float4 street_fragment_material_textured_probe(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], texture2d<float> baseColor [[texture(0)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_material_probe(in, camera, factors, baseColor.sample(s, in.uv).rgb,
                                environment_normal(in.normal), 1.0f, coefficients, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_textured_probe_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], texture2d<float> baseColor [[texture(0)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_material_probe(in, camera, factors, baseColor.sample(s, in.uv).rgb,
                                environment_normal(in.normal), 1.0f, coefficients, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_textured_probe_shadow(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]], texture2d<float> baseColor [[texture(0)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_material_probe(in, camera, factors, baseColor.sample(s, in.uv).rgb,
                                environment_normal(in.normal), shadow_visibility(in.world, shadow, map), coefficients,
                                emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_textured_probe_shadow_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]], texture2d<float> baseColor [[texture(0)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_material_probe(in, camera, factors, baseColor.sample(s, in.uv).rgb,
                                environment_normal(in.normal), shadow_visibility(in.world, shadow, map), coefficients,
                                emissiveFactor.xyz, clearcoatLayer);
}

// Integrate three curved fibers over a pixel in local strip coordinates.
// A guard band leaves room for the filter before raster coverage ends.
static float fiber_coverage(float2 uv, float4 gradients) {
    float width = max(length(gradients.xz), 1.0e-5f);
    float root = smoothstep(0.0f, 0.65f, uv.y);
    float3 middle = float3(0.265f, 0.5f, 0.735f)
        + float3(0.026f, -0.018f, -0.031f) * sin(6.28f * uv.y);
    float3 radius = float3(0.068f, 0.084f, 0.058f) * mix(0.32f, 1.0f, root);
    float3 left = max(middle - radius, uv.x - 0.5f * width);
    float3 right = min(middle + radius, uv.x + 0.5f * width);
    return saturate(dot(max(right - left, 0.0f), float3(0.87f, 0.95f, 0.8f)) / width);
}

fragment float4 street_fragment_skin_fibers_probe(SkinSurface in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    float4 gradients = in.gradients();
    Varying v = in.center();
    float4 result = shade_mapped_probe(v, camera, factors, baseColor, metallicRoughness, normalMap, 1.0f,
                                       coefficients, emissiveFactor.xyz, clearcoatLayer, &gradients, nullptr, uint(emissiveFactor.w));
    return float4(result.rgb, fiber_coverage(v.uv, gradients));
}

fragment float4 street_fragment_skin_mapped_probe(SkinSurface in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    float4 gradients = in.gradients();
    return shade_mapped_probe(in.center(), camera, factors, baseColor, metallicRoughness, normalMap, 1.0f,
                              coefficients, emissiveFactor.xyz, clearcoatLayer, &gradients, nullptr, uint(emissiveFactor.w));
}

fragment float4 street_fragment_skin_diffusion_probe(SkinSurface in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]],
        constant float4 *diffusion [[buffer(9)]]) {
    float4 gradients = in.gradients();
    return shade_mapped_probe(in.center(), camera, factors, baseColor, metallicRoughness, normalMap, 1.0f,
                              coefficients, emissiveFactor.xyz, clearcoatLayer, &gradients, diffusion, uint(emissiveFactor.w));
}

fragment float4 street_fragment_material_mapped_probe(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_mapped_probe(in, camera, factors, baseColor, metallicRoughness, normalMap, 1.0f,
                              coefficients, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_mapped_probe_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_mapped_probe(in, camera, factors, baseColor, metallicRoughness, normalMap, 1.0f,
                              coefficients, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_mapped_probe_shadow(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_mapped_probe(in, camera, factors, baseColor, metallicRoughness, normalMap,
                              shadow_visibility(in.world, shadow, map), coefficients, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_mapped_probe_shadow_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        constant float4 *coefficients [[buffer(6)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_mapped_probe(in, camera, factors, baseColor, metallicRoughness, normalMap,
                              shadow_visibility(in.world, shadow, map), coefficients, emissiveFactor.xyz, clearcoatLayer);
}

static float4 shade_instanced(Varying in, constant Camera &camera,
                              constant InstancedMaterialPalette &palette, bool hdr, float sunVisibility,
                              float3 upper, float3 lower, bool hasEnvironment) {
    float4 selected = float4(0);
    if (in.surface == 2) selected = palette.road;
    else if (in.surface == 3) selected = palette.structures;
    else if (in.surface == 4) selected = palette.vehicleBody;
    if (selected.z > 0.5f) {
        float3 n = hasEnvironment ? environment_normal(in.normal) : normalize(in.normal);
        return shade_material_normal(in, camera, selected.xy, float3(1.0f), n, sunVisibility, upper, lower, hasEnvironment);
    }
    return shade_street(in, camera, hdr, float3(1.0f), sunVisibility);
}

fragment float4 street_fragment_instanced_material(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                                   constant InstancedMaterialPalette &palette [[buffer(1)]]) {
    return shade_instanced(in, camera, palette, false, 1.0f, float3(0), float3(0), false);
}

fragment float4 street_fragment_instanced_material_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                                       constant InstancedMaterialPalette &palette [[buffer(1)]]) {
    return shade_instanced(in, camera, palette, true, 1.0f, float3(0), float3(0), false);
}

// These maps are linear data: roughness in green, metallic in blue, tangent normal in RGB.
static float4 shade_mapped(Varying in, constant Camera &camera, constant float4 &factors,
                           texture2d<float> baseColor, texture2d<float> metallicRoughness,
                           texture2d<float> normalMap, sampler uvSampler, float sunVisibility,
                           float3 upper, float3 lower, bool hasEnvironment,
                           constant float4 *environment = nullptr,
                           float3 emissiveFactor = float3(0.0f),
                           float2 clearcoat = float2(0.0f),
                           thread const float4 *gradients = nullptr,
                           constant float4 *diffusion = nullptr) {
    float4 data = sample_mapped(metallicRoughness, uvSampler, in.uv, gradients);
    float2 sampledFactors = float2(factors.x * data.b, factors.y * data.g);
    float n2 = dot(in.normal, in.normal);
    float3 n = n2 > 1e-8f ? in.normal * rsqrt(n2) : float3(0, 1, 0);
    if (factors.z > 0.5f) {
        float3 tangent = in.tangent.xyz - n * dot(n, in.tangent.xyz);
        float t2 = dot(tangent, tangent);
        if (t2 < 1e-8f) {
            float3 axis = abs(n.y) < 0.9f ? float3(0, 1, 0) : float3(1, 0, 0);
            tangent = cross(axis, n);
            t2 = dot(tangent, tangent);
        }
        tangent *= rsqrt(max(t2, 1e-8f));
        float3 bitangent = cross(n, tangent) * (in.tangent.w < 0 ? -1.0f : 1.0f);
        float3 local = decode_scaled_tangent_normal(sample_mapped(normalMap, uvSampler, in.uv, gradients).rgb,
                                                    factors.w);
        float3 mapped = tangent * local.x + bitangent * local.y + n * local.z;
        float mapped2 = dot(mapped, mapped);
        n = mapped2 > 1e-8f ? mapped * rsqrt(mapped2) : n;
    }
    return shade_material_normal(in, camera, sampledFactors, sample_mapped(baseColor, uvSampler, in.uv, gradients).rgb, n,
                                 sunVisibility, upper, lower, hasEnvironment, environment, emissiveFactor, clearcoat, diffusion, data.a);
}

fragment float4 street_fragment_skin_fibers(SkinSurface in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    float4 gradients = in.gradients();
    Varying v = in.center();
    float4 result = shade_mapped(v, camera, factors, baseColor, metallicRoughness, normalMap, s, 1.0f,
                                 float3(0), float3(0), false, nullptr, emissiveFactor.xyz, clearcoatLayer, &gradients);
    return float4(result.rgb, fiber_coverage(v.uv, gradients));
}

fragment float4 street_fragment_skin_mapped(SkinSurface in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                                constant float4 &factors [[buffer(1)]],
                                                texture2d<float> baseColor [[texture(0)]],
                                                texture2d<float> metallicRoughness [[texture(1)]],
                                                texture2d<float> normalMap [[texture(2)]],
                                                constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    float4 gradients = in.gradients();
    return shade_mapped(in.center(), camera, factors, baseColor, metallicRoughness, normalMap, uvSampler, 1.0f,
                        float3(0), float3(0), false, nullptr, emissiveFactor.xyz, clearcoatLayer, &gradients);
}

fragment float4 street_fragment_skin_diffusion(SkinSurface in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                                constant float4 &factors [[buffer(1)]],
                                                texture2d<float> baseColor [[texture(0)]],
                                                texture2d<float> metallicRoughness [[texture(1)]],
                                                texture2d<float> normalMap [[texture(2)]],
                                                constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]],
        constant float4 *diffusion [[buffer(9)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    float4 gradients = in.gradients();
    return shade_mapped(in.center(), camera, factors, baseColor, metallicRoughness, normalMap, uvSampler, 1.0f,
                        float3(0), float3(0), false, nullptr, emissiveFactor.xyz, clearcoatLayer, &gradients, diffusion);
}

fragment float4 street_fragment_material_mapped(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                                constant float4 &factors [[buffer(1)]],
                                                texture2d<float> baseColor [[texture(0)]],
                                                texture2d<float> metallicRoughness [[texture(1)]],
                                                texture2d<float> normalMap [[texture(2)]],
                                                constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    return shade_mapped(in, camera, factors, baseColor, metallicRoughness, normalMap, uvSampler, 1.0f,
                        float3(0), float3(0), false, nullptr, emissiveFactor.xyz, clearcoatLayer);
}

fragment float4 street_snapshot_fragment_material_mapped(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]],
        constant float4 &factors [[buffer(1)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        sampler materialSampler [[sampler(0)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    // Keep all three maps on this triangle's footprint, including at thin edges.
    float4 gradients = surface.gradients();
    return shade_mapped(surface.center(), camera, factors, baseColor, metallicRoughness, normalMap, materialSampler, 1.0f,
                        float3(0), float3(0), false, environment, emissiveFactor.xyz, clearcoatLayer, &gradients);
}

// Only the current posed mesh writes this map. Do not attenuate the
// receiver's local lights, indirect terms, emission or alpha.
static float posed_visibility(float3 world, constant float4x4 &projection,
                              constant float4 &parameters, depth2d<float> map) {
    float3 p = shadow_position(world, projection);
    float2 uv = shadow_uv(p);
    if (any(uv < 0.f) || any(uv > 1.f) || p.z < 0.f || p.z > 1.f) return 1.f;
    constexpr sampler depth(coord::normalized, address::clamp_to_edge, filter::nearest);
    constexpr sampler compare(coord::normalized, address::clamp_to_edge, filter::linear, compare_func::less_equal);
    float reference = p.z - parameters.x;
    // Tight contact and a bounded widening for distant blockers. Four
    // bilinear comparisons regardless of map coverage or mesh complexity.
    float gap = max(0.f, reference - map.sample(depth, uv)) / parameters.y;
    float offset = min(1.5f, gap * 0.005f / parameters.z) * parameters.w;
    float2 d = float2(offset, offset);
    float2 e = float2(offset, -offset);
    return 0.25f * (map.sample_compare(compare, uv + d, reference)
                  + map.sample_compare(compare, uv - d, reference)
                  + map.sample_compare(compare, uv + e, reference)
                  + map.sample_compare(compare, uv - e, reference));
}

fragment float4 street_snapshot_receiver_material(
        Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant float4 *environment [[buffer(2)]],
        constant float4x4 &projection [[buffer(3)]], constant float4 &parameters [[buffer(4)]],
        depth2d<float> map [[texture(3)]], constant float4 &emissiveFactor [[buffer(7)]],
        constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_material_normal(in, camera, factors, float3(1), normalize(in.normal),
                                 posed_visibility(in.world, projection, parameters, map),
                                 float3(0), float3(0), false, environment, emissiveFactor.xyz, clearcoatLayer);
}

fragment float4 street_snapshot_receiver_textured(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant float4 *environment [[buffer(2)]],
        constant float4x4 &projection [[buffer(3)]], constant float4 &parameters [[buffer(4)]],
        depth2d<float> map [[texture(3)]], texture2d<float> baseColor [[texture(0)]],
        sampler materialSampler [[sampler(0)]], constant float4 &emissiveFactor [[buffer(7)]],
        constant float2 &clearcoatLayer [[buffer(8)]]) {
    Varying in = surface.center();
    float4 gradients = surface.gradients();
    float3 albedo = sample_mapped(baseColor, materialSampler, in.uv, &gradients).rgb;
    return shade_material_normal(in, camera, factors, albedo, normalize(in.normal),
                                 posed_visibility(in.world, projection, parameters, map),
                                 float3(0), float3(0), false, environment, emissiveFactor.xyz, clearcoatLayer);
}

fragment float4 street_snapshot_receiver_mapped(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float4 &factors [[buffer(1)]],
        constant float4x4 &projection [[buffer(3)]], constant float4 &parameters [[buffer(4)]],
        depth2d<float> map [[texture(3)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        sampler materialSampler [[sampler(0)]], constant float4 &emissiveFactor [[buffer(7)]],
        constant float2 &clearcoatLayer [[buffer(8)]]) {
    Varying in = surface.center();
    float4 gradients = surface.gradients();
    return shade_mapped(in, camera, factors, baseColor, metallicRoughness, normalMap, materialSampler,
                        posed_visibility(in.world, projection, parameters, map), float3(0), float3(0),
                        false, environment, emissiveFactor.xyz, clearcoatLayer, &gradients);
}

// Filter coverage instead of normal direction, and shade the discrete
// distribution in linear light. Only the explicit opt-in pipeline calls this.
fragment float4 street_fragment_material_normal_distribution(
        Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], constant float4 *directions [[buffer(5)]],
        constant float &normalScale [[buffer(4)]],
        texture2d<float> baseColor [[texture(0)]], texture2d<float> metallicRoughness [[texture(1)]],
        texture2d<float> coverage [[texture(2)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    float4 data = metallicRoughness.sample(uvSampler, in.uv);
    float2 sampledFactors = factors.xy * float2(data.b, data.g);
    float3 base = baseColor.sample(uvSampler, in.uv).rgb;
    float4 weights = coverage.sample(uvSampler, in.uv);
    float3 n = environment_normal(in.normal);
    float3 tangent = in.tangent.xyz - n * dot(n, in.tangent.xyz);
    float t2 = dot(tangent, tangent);
    if (t2 < 1e-8f) {
        float3 axis = abs(n.y) < 0.9f ? float3(0, 1, 0) : float3(1, 0, 0);
        tangent = cross(axis, n);
        t2 = dot(tangent, tangent);
    }
    tangent *= rsqrt(max(t2, 1e-8f));
    float3 bitangent = cross(n, tangent) * (in.tangent.w < 0 ? -1.0f : 1.0f);
    float3 color = 0.0f;
    float total = 0.0f;
    for (uint i = 0; i < min(uint(factors.w), 4u); ++i) {
        if (weights[i] <= 0.0f) continue;
        float3 local = decode_scaled_tangent_normal(directions[i].xyz / 255.0f, normalScale);
        float3 mapped = tangent * local.x + bitangent * local.y + n * local.z;
        float lengthSquared = dot(mapped, mapped);
        float3 orientation = lengthSquared > 1e-8f ? mapped * rsqrt(lengthSquared) : n;
        color += weights[i] * shade_material_normal(in, camera, sampledFactors, base, orientation,
                                                     1.0f, float3(0), float3(0), false, nullptr,
                                                     emissiveFactor.xyz, clearcoatLayer).rgb;
        total += weights[i];
    }
    return total > 0.0f ? float4(color / total, 1.0f) :
        shade_material_normal(in, camera, sampledFactors, base, n, 1.0f, float3(0), float3(0), false,
                              nullptr, emissiveFactor.xyz, clearcoatLayer);
}

fragment float4 street_fragment_shadow(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                        constant DirectionalShadow &shadow [[buffer(2)]], depth2d<float> map [[texture(3)]]) {
    return shade_street(in, camera, false, float3(1), shadow_visibility(in.world, shadow, map));
}
fragment float4 street_fragment_shadow_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                            constant DirectionalShadow &shadow [[buffer(2)]], depth2d<float> map [[texture(3)]]) {
    return shade_street(in, camera, true, float3(1), shadow_visibility(in.world, shadow, map));
}
fragment float4 street_fragment_instanced_shadow(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant InstancedMaterialPalette &palette [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]]) {
    return shade_instanced(in, camera, palette, false, shadow_visibility(in.world, shadow, map), float3(0), float3(0), false);
}
fragment float4 street_fragment_instanced_shadow_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant InstancedMaterialPalette &palette [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]]) {
    return shade_instanced(in, camera, palette, true, shadow_visibility(in.world, shadow, map), float3(0), float3(0), false);
}
fragment float4 street_fragment_textured_shadow(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant DirectionalShadow &shadow [[buffer(2)]], texture2d<float> baseColor [[texture(0)]],
        depth2d<float> map [[texture(3)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_street(in, camera, false, baseColor.sample(uvSampler, in.uv).rgb, shadow_visibility(in.world, shadow, map));
}
fragment float4 street_fragment_material_shadow(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        depth2d<float> map [[texture(3)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_material_normal(in, camera, factors, float3(1), normalize(in.normal), shadow_visibility(in.world, shadow, map),
                                 float3(0), float3(0), false, nullptr, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_textured_shadow(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        texture2d<float> baseColor [[texture(0)]], depth2d<float> map [[texture(3)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_material_normal(in, camera, factors, baseColor.sample(uvSampler, in.uv).rgb,
                                 normalize(in.normal), shadow_visibility(in.world, shadow, map), float3(0), float3(0),
                                 false, nullptr, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_mapped_shadow(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        texture2d<float> baseColor [[texture(0)]], texture2d<float> metallicRoughness [[texture(1)]],
        texture2d<float> normalMap [[texture(2)]], depth2d<float> map [[texture(3)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    return shade_mapped(in, camera, factors, baseColor, metallicRoughness, normalMap, uvSampler,
                        shadow_visibility(in.world, shadow, map), float3(0), float3(0), false, nullptr,
                        emissiveFactor.xyz, clearcoatLayer);
}

// Environment variants are separate pipeline entry points; legacy shaders never
// read an unbound environment uniform and retain the original ambient term.
fragment float4 street_fragment_instanced_material_environment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant InstancedMaterialPalette &palette [[buffer(1)]], constant Environment &environment [[buffer(3)]]) {
    return shade_instanced(in, camera, palette, false, 1.0f, environment.upper.rgb, environment.lower.rgb, true);
}
fragment float4 street_fragment_instanced_material_environment_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant InstancedMaterialPalette &palette [[buffer(1)]], constant Environment &environment [[buffer(3)]]) {
    return shade_instanced(in, camera, palette, true, 1.0f, environment.upper.rgb, environment.lower.rgb, true);
}
fragment float4 street_fragment_instanced_shadow_environment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant InstancedMaterialPalette &palette [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        constant Environment &environment [[buffer(3)]], depth2d<float> map [[texture(3)]]) {
    return shade_instanced(in, camera, palette, false, shadow_visibility(in.world, shadow, map),
                           environment.upper.rgb, environment.lower.rgb, true);
}
fragment float4 street_fragment_instanced_shadow_environment_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant InstancedMaterialPalette &palette [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        constant Environment &environment [[buffer(3)]], depth2d<float> map [[texture(3)]]) {
    return shade_instanced(in, camera, palette, true, shadow_visibility(in.world, shadow, map),
                           environment.upper.rgb, environment.lower.rgb, true);
}
fragment float4 street_fragment_material_environment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant Environment &environment [[buffer(3)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_material_normal(in, camera, factors, float3(1), environment_normal(in.normal), 1.0f,
                                 environment.upper.rgb, environment.lower.rgb, true, nullptr, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_textured_environment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant Environment &environment [[buffer(3)]],
        texture2d<float> baseColor [[texture(0)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_material_normal(in, camera, factors, baseColor.sample(uvSampler, in.uv).rgb, environment_normal(in.normal), 1.0f,
                                 environment.upper.rgb, environment.lower.rgb, true, nullptr, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_mapped_environment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], constant Environment &environment [[buffer(3)]],
        texture2d<float> baseColor [[texture(0)]], texture2d<float> metallicRoughness [[texture(1)]],
        texture2d<float> normalMap [[texture(2)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    return shade_mapped(in, camera, factors, baseColor, metallicRoughness, normalMap, uvSampler, 1.0f,
                        environment.upper.rgb, environment.lower.rgb, true, nullptr, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_shadow_environment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        constant Environment &environment [[buffer(3)]], depth2d<float> map [[texture(3)]],
        constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    return shade_material_normal(in, camera, factors, float3(1), environment_normal(in.normal), shadow_visibility(in.world, shadow, map),
                                 environment.upper.rgb, environment.lower.rgb, true, nullptr, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_textured_shadow_environment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        constant Environment &environment [[buffer(3)]], texture2d<float> baseColor [[texture(0)]],
        depth2d<float> map [[texture(3)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_material_normal(in, camera, factors, baseColor.sample(uvSampler, in.uv).rgb, environment_normal(in.normal),
                                 shadow_visibility(in.world, shadow, map), environment.upper.rgb, environment.lower.rgb,
                                 true, nullptr, emissiveFactor.xyz, clearcoatLayer);
}
fragment float4 street_fragment_material_mapped_shadow_environment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 &factors [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
        constant Environment &environment [[buffer(3)]], texture2d<float> baseColor [[texture(0)]],
        texture2d<float> metallicRoughness [[texture(1)]], texture2d<float> normalMap [[texture(2)]],
        depth2d<float> map [[texture(3)]], constant float4 &emissiveFactor [[buffer(7)]], constant float2 &clearcoatLayer [[buffer(8)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    return shade_mapped(in, camera, factors, baseColor, metallicRoughness, normalMap, uvSampler,
                        shadow_visibility(in.world, shadow, map), environment.upper.rgb, environment.lower.rgb, true,
                        nullptr, emissiveFactor.xyz, clearcoatLayer);
}

// The selected shell is a separate bounded draw. Sample before the face branch
// so implicit derivatives remain defined at primitive edges. The full texture
// is an isolated tile, including its mip chain; no atlas neighbor can bleed in.
static float4 sample_at_texture_footprint(texture2d<float> texture, sampler textureSampler, float2 uv,
                                          constant Camera &camera) {
    float2 scale = camera.textureFootprintScale.xy;
    if (all(scale == float2(1.0f))) return texture.sample(textureSampler, uv);
    return texture.sample(textureSampler, uv,
                          gradient2d(dfdx(uv) * scale.x, dfdy(uv) * scale.y));
}

// Package-local benchmark probe. It uses the same sampler helper and Camera
// uniform as the frontage path, but writes the sampled texel directly so a
// known-frequency signal can validate the actual fragment sampling footprint.
struct TextureFootprintProbeVertex { float4 position; float2 uv; float2 padding; };
struct TextureFootprintProbeVarying { float4 position [[position]]; float2 uv; };

vertex TextureFootprintProbeVarying street_texture_footprint_probe_vertex(
    uint vid [[vertex_id]], const device TextureFootprintProbeVertex *vertices [[buffer(0)]]) {
    TextureFootprintProbeVarying out;
    out.position = vertices[vid].position;
    out.uv = vertices[vid].uv;
    return out;
}

fragment float4 street_texture_footprint_probe_fragment(
    TextureFootprintProbeVarying in [[stage_in]], constant Camera &camera [[buffer(0)]],
    texture2d<float> texture [[texture(0)]]) {
    constexpr sampler tileSampler(coord::normalized, address::repeat, filter::linear, mip_filter::linear,
                                  max_anisotropy(4));
    return sample_at_texture_footprint(texture, tileSampler, in.uv, camera);
}

static float4 shade_frontage(Varying in, constant Camera &camera, constant InstancedMaterialPalette &palette,
                             constant float4 &settings, texture2d<float> baseColor, texture2d<float> dataMap,
                             bool hdr, float sunVisibility, float3 upper, float3 lower, bool environment) {
    constexpr sampler tileSampler(coord::normalized, address::repeat, filter::linear, mip_filter::linear, max_anisotropy(4));
    float2 uv = in.world.zy * settings.z;
    float3 base = sample_at_texture_footprint(baseColor, tileSampler, uv, camera).rgb;
    float4 data = sample_at_texture_footprint(dataMap, tileSampler, uv, camera);
    if (in.normal.x * settings.w < -0.5f) {
        in.color.rgb = float3(1);
        return shade_material_normal(in, camera, float2(settings.x * data.b, settings.y * data.g),
                                     base, normalize(in.normal), sunVisibility, upper, lower, environment);
    }
    return shade_instanced(in, camera, palette, hdr, sunVisibility, upper, lower, environment);
}

static float4 shade_frontage_probe(Varying in, constant Camera &camera, constant InstancedMaterialPalette &palette,
                                   constant float4 &settings, texture2d<float> baseColor, texture2d<float> dataMap,
                                   bool hdr, float sunVisibility, constant float4 *coefficients) {
    constexpr sampler tileSampler(coord::normalized, address::repeat, filter::linear, mip_filter::linear, max_anisotropy(4));
    float2 uv = in.world.zy * settings.z;
    float3 base = sample_at_texture_footprint(baseColor, tileSampler, uv, camera).rgb;
    float4 data = sample_at_texture_footprint(dataMap, tileSampler, uv, camera);
    if (in.normal.x * settings.w < -0.5f) {
        in.color.rgb = float3(1);
        return shade_material_probe(in, camera, float2(settings.x * data.b, settings.y * data.g),
                                    base, normalize(in.normal), sunVisibility, coefficients);
    }
    return shade_instanced_probe(in, camera, palette, hdr, sunVisibility, coefficients);
}

fragment float4 street_fragment_frontage_probe(
    Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]], constant float4 &settings [[buffer(4)]],
    texture2d<float> baseColor [[texture(0)]], texture2d<float> dataMap [[texture(1)]],
    constant float4 *coefficients [[buffer(6)]]) {
    return shade_frontage_probe(in, camera, palette, settings, baseColor, dataMap, false, 1.0f, coefficients);
}

fragment float4 street_fragment_frontage_probe_hdr(
    Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]], constant float4 &settings [[buffer(4)]],
    texture2d<float> baseColor [[texture(0)]], texture2d<float> dataMap [[texture(1)]],
    constant float4 *coefficients [[buffer(6)]]) {
    return shade_frontage_probe(in, camera, palette, settings, baseColor, dataMap, true, 1.0f, coefficients);
}

fragment float4 street_fragment_frontage_shadow_probe(
    Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
    texture2d<float> baseColor [[texture(0)]], texture2d<float> dataMap [[texture(1)]],
    depth2d<float> shadowMap [[texture(3)]], constant float4 &settings [[buffer(4)]],
    constant float4 *coefficients [[buffer(6)]]) {
    return shade_frontage_probe(in, camera, palette, settings, baseColor, dataMap, false,
                                shadow_visibility(in.world, shadow, shadowMap), coefficients);
}

fragment float4 street_fragment_frontage_shadow_probe_hdr(
    Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]], constant DirectionalShadow &shadow [[buffer(2)]],
    texture2d<float> baseColor [[texture(0)]], texture2d<float> dataMap [[texture(1)]],
    depth2d<float> shadowMap [[texture(3)]], constant float4 &settings [[buffer(4)]],
    constant float4 *coefficients [[buffer(6)]]) {
    return shade_frontage_probe(in, camera, palette, settings, baseColor, dataMap, true,
                                shadow_visibility(in.world, shadow, shadowMap), coefficients);
}

fragment float4 street_fragment_frontage(
    Varying in [[stage_in]],
    constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]],
    constant float4 &settings [[buffer(4)]],
    texture2d<float> baseColor [[texture(0)]],
    texture2d<float> dataMap [[texture(1)]]) {
    return shade_frontage(in, camera, palette, settings, baseColor, dataMap, false, 1.0f, float3(0), float3(0), false);
}

fragment float4 street_fragment_frontage_hdr(
    Varying in [[stage_in]],
    constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]],
    constant float4 &settings [[buffer(4)]],
    texture2d<float> baseColor [[texture(0)]],
    texture2d<float> dataMap [[texture(1)]]) {
    return shade_frontage(in, camera, palette, settings, baseColor, dataMap, true, 1.0f, float3(0), float3(0), false);
}

fragment float4 street_fragment_frontage_environment(
    Varying in [[stage_in]],
    constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]],
    constant float4 &settings [[buffer(4)]],
    texture2d<float> baseColor [[texture(0)]],
    texture2d<float> dataMap [[texture(1)]],
    constant Environment &environment [[buffer(3)]]) {
    return shade_frontage(in, camera, palette, settings, baseColor, dataMap, false, 1.0f, environment.upper.rgb, environment.lower.rgb, true);
}

fragment float4 street_fragment_frontage_environment_hdr(
    Varying in [[stage_in]],
    constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]],
    constant float4 &settings [[buffer(4)]],
    texture2d<float> baseColor [[texture(0)]],
    texture2d<float> dataMap [[texture(1)]],
    constant Environment &environment [[buffer(3)]]) {
    return shade_frontage(in, camera, palette, settings, baseColor, dataMap, true, 1.0f, environment.upper.rgb, environment.lower.rgb, true);
}

fragment float4 street_fragment_frontage_shadow(
    Varying in [[stage_in]],
    constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]],
    constant float4 &settings [[buffer(4)]],
    texture2d<float> baseColor [[texture(0)]],
    texture2d<float> dataMap [[texture(1)]],
    constant DirectionalShadow &shadow [[buffer(2)]],
    depth2d<float> shadowMap [[texture(3)]]) {
    return shade_frontage(in, camera, palette, settings, baseColor, dataMap, false, shadow_visibility(in.world, shadow, shadowMap), float3(0), float3(0), false);
}

fragment float4 street_fragment_frontage_shadow_hdr(
    Varying in [[stage_in]],
    constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]],
    constant float4 &settings [[buffer(4)]],
    texture2d<float> baseColor [[texture(0)]],
    texture2d<float> dataMap [[texture(1)]],
    constant DirectionalShadow &shadow [[buffer(2)]],
    depth2d<float> shadowMap [[texture(3)]]) {
    return shade_frontage(in, camera, palette, settings, baseColor, dataMap, true, shadow_visibility(in.world, shadow, shadowMap), float3(0), float3(0), false);
}

fragment float4 street_fragment_frontage_shadow_environment(
    Varying in [[stage_in]],
    constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]],
    constant float4 &settings [[buffer(4)]],
    texture2d<float> baseColor [[texture(0)]],
    texture2d<float> dataMap [[texture(1)]],
    constant DirectionalShadow &shadow [[buffer(2)]],
    depth2d<float> shadowMap [[texture(3)]],
    constant Environment &environment [[buffer(3)]]) {
    return shade_frontage(in, camera, palette, settings, baseColor, dataMap, false, shadow_visibility(in.world, shadow, shadowMap), environment.upper.rgb, environment.lower.rgb, true);
}

fragment float4 street_fragment_frontage_shadow_environment_hdr(
    Varying in [[stage_in]],
    constant Camera &camera [[buffer(0)]],
    constant InstancedMaterialPalette &palette [[buffer(1)]],
    constant float4 &settings [[buffer(4)]],
    texture2d<float> baseColor [[texture(0)]],
    texture2d<float> dataMap [[texture(1)]],
    constant DirectionalShadow &shadow [[buffer(2)]],
    depth2d<float> shadowMap [[texture(3)]],
    constant Environment &environment [[buffer(3)]]) {
    return shade_frontage(in, camera, palette, settings, baseColor, dataMap, true, shadow_visibility(in.world, shadow, shadowMap), environment.upper.rgb, environment.lower.rgb, true);
}

#endif // AEGIS_SURFACE_LIBRARY
