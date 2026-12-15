#include <metal_stdlib>
using namespace metal;

struct CutoutVertex { float4 position; float4 uv; };
struct CutoutVarying { float4 position [[position]]; float2 uv; };

vertex CutoutVarying cutout_vertex(uint index [[vertex_id]],
                                    device const CutoutVertex *vertices [[buffer(0)]],
                                    constant float4x4 &clipFromMesh [[buffer(1)]]) {
    return {clipFromMesh * vertices[index].position, vertices[index].uv.xy};
}

fragment float4 cutout_color(CutoutVarying in [[stage_in]],
                              texture2d<float> image [[texture(0)]],
                              constant float4 &material [[buffer(0)]]) {
    constexpr sampler lookup(coord::normalized, address::clamp_to_edge,
                             filter::nearest, mip_filter::nearest);
    float4 sample = image.sample(lookup, in.uv);
    if (round(sample.a * 255.0f) < material.w) discard_fragment();
    return float4(sample.rgb * material.xyz, 1.0f);
}
