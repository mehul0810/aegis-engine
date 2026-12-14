#include <metal_stdlib>
using namespace metal;

struct SkinVertex {
    float4 point;
    float4 normal;
    float4 texcoord;
};

kernel void deform_skin(
    device const SkinVertex *rest [[buffer(0)]],
    device const float4 *restTangents [[buffer(1)]],
    device const ushort4 *joints [[buffer(2)]],
    device const float4 *weights [[buffer(3)]],
    device const float4x4 *palette [[buffer(4)]],
    device SkinVertex *vertices [[buffer(5)]],
    device float4 *tangents [[buffer(6)]],
    uint index [[thread_position_in_grid]]
) {
    float4x4 blend = float4x4(0.0f);
    for (uint lane = 0; lane < 4; ++lane) {
        blend += palette[joints[index][lane]] * weights[index][lane];
    }
    const SkinVertex source = rest[index];
    const float4 restTangent = restTangents[index];
    SkinVertex posed = source;
    float4 tangent = restTangent;
    const float4 point = blend * source.point;
    if (all(isfinite(point))) {
        posed.point = point;
        const float3x3 linear = float3x3(blend[0].xyz, blend[1].xyz, blend[2].xyz);
        const float3x3 cofactor = float3x3(cross(linear[1], linear[2]),
                                           cross(linear[2], linear[0]),
                                           cross(linear[0], linear[1]));
        const float determinant = dot(linear[0], cofactor[0]);
        if (isfinite(determinant) && abs(determinant) > 1.0e-8f) {
            const float orientation = determinant < 0.0f ? -1.0f : 1.0f;
            const float3 n = (cofactor * source.normal.xyz) * orientation;
            const float normalSquared = dot(n, n);
            if (isfinite(normalSquared) && normalSquared > 1.0e-12f) {
                const float3 normal = n * rsqrt(normalSquared);
                if (restTangent.w == 0.0f) {
                    posed.normal = float4(normal, 0.0f);
                } else {
                    const float3 t = linear * restTangent.xyz;
                    const float3 ortho = t - normal * dot(t, normal);
                    const float tangentSquared = dot(ortho, ortho);
                    if (isfinite(tangentSquared) && tangentSquared > 1.0e-12f) {
                        posed.normal = float4(normal, 0.0f);
                        tangent = float4(ortho * rsqrt(tangentSquared), restTangent.w * orientation);
                    }
                }
            }
        }
    }
    vertices[index] = posed;
    tangents[index] = tangent;
}

// Rigid palette entries store XYZW real and dual quaternions in the first
// two columns. Keeping the original stride preserves the three-slot budget.
static float3 rotate_rigid(float4 q, float3 p) {
    return p + 2.0f * cross(q.xyz, cross(q.xyz, p) + q.w * p);
}

kernel void deform_rigid_skin(
    device const SkinVertex *rest [[buffer(0)]],
    device const float4 *restTangents [[buffer(1)]],
    device const ushort4 *joints [[buffer(2)]],
    device const float4 *weights [[buffer(3)]],
    device const float4x4 *palette [[buffer(4)]],
    device SkinVertex *vertices [[buffer(5)]],
    device float4 *tangents [[buffer(6)]],
    uint index [[thread_position_in_grid]]
) {
    const float4 w = weights[index];
    const ushort4 j = joints[index];
    uint dominant = 0;
    for (uint i = 1; i < 4; ++i) {
        if (w[i] > w[dominant]) dominant = i;
    }
    const float4 reference = palette[j[dominant]][0];
    float4 real = 0, dual = 0;
    for (uint i = 0; i < 4; ++i) {
        if (w[i] == 0) continue;
        const float4 r = palette[j[i]][0];
        const float signedWeight = dot(reference, r) < 0 ? -w[i] : w[i];
        real += signedWeight * r;
        dual += signedWeight * palette[j[i]][1];
    }
    // The largest influence is at least 1/4 and all other contributions
    // project nonnegatively onto it. Only rigid, finite inputs are admitted.
    const float scale = rsqrt(dot(real, real));
    real *= scale;
    dual *= scale;
    const float3 translation = 2.0f * (real.w * dual.xyz - dual.w * real.xyz + cross(real.xyz, dual.xyz));
    SkinVertex result = rest[index];
    result.point = float4(rotate_rigid(real, result.point.xyz) + translation, 1);
    result.normal = float4(rotate_rigid(real, result.normal.xyz), 0);
    const float4 t = restTangents[index];
    vertices[index] = result;
    tangents[index] = float4(rotate_rigid(real, t.xyz), t.w);
}
