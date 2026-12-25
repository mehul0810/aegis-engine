#include <metal_stdlib>
using namespace metal;

struct AegisSkinVertexIn {
    float4 position;      // xyz = rest position
    float4 normal;        // xyz = rest normal
    float4 uv;            // xy = uv
    ushort4 joints;       // up to 4 bone indices relative to mesh palette base
    float4 weights;       // normalized bone weights
};

struct AegisSkinVertexOut {
    float4 position;      // xyz = posed position
    float4 normal;        // xyz = posed normal
    float4 uv;            // xy = uv
};

struct AegisSkinMeshDispatch {
    uint vertexCount;
    uint paletteBase;
    uint correctiveWeight; // float bits encoded via as_type<float> (0 when unused)
    uint outputBase;
};

/// Batched GPU linear blend skinning kernel with optional pose-space corrective delta.
/// Supports hero characters (>100k vertices) and dense crowds in one compute dispatch.
kernel void aegis_batched_skin(
    constant AegisSkinMeshDispatch& params [[buffer(0)]],
    constant AegisSkinVertexIn* restVertices [[buffer(1)]],
    constant float4x4* palette [[buffer(2)]],
    constant float4* correctiveDeltas [[buffer(3)]],
    device AegisSkinVertexOut* outVertices [[buffer(4)]],
    uint tid [[thread_position_in_grid]]) {
    if (tid >= params.vertexCount) return;
    const AegisSkinVertexIn v = restVertices[tid];
    const float corrWeight = as_type<float>(params.correctiveWeight);

    float3 basePos = v.position.xyz;
    if (corrWeight != 0.0f) {
        basePos += correctiveDeltas[tid].xyz * corrWeight;
    }

    float4x4 skin = palette[params.paletteBase + v.joints.x] * v.weights.x
                  + palette[params.paletteBase + v.joints.y] * v.weights.y
                  + palette[params.paletteBase + v.joints.z] * v.weights.z
                  + palette[params.paletteBase + v.joints.w] * v.weights.w;

    const float4 posedPos = skin * float4(basePos, 1.0f);
    const float3x3 normalMat = float3x3(skin[0].xyz, skin[1].xyz, skin[2].xyz);
    const float3 rawN = normalMat * v.normal.xyz;
    const float3 posedN = length_squared(rawN) > 1e-10f ? normalize(rawN) : float3(0.0f, 1.0f, 0.0f);

    AegisSkinVertexOut out;
    out.position = float4(posedPos.xyz, 1.0f);
    out.normal = float4(posedN, 0.0f);
    out.uv = v.uv;
    outVertices[params.outputBase + tid] = out;
}
