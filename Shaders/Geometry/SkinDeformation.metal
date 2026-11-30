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
