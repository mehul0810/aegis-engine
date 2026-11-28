#include <metal_stdlib>
using namespace metal;

struct Vertex { float4 point; float4 normal; float4 texcoord; };
struct Instance { float4 originHeading; float4 scaleMaterial; float4 color; };
struct Camera { float4x4 viewProjection; float4 eye; float4 lightPositionRange; float4 lightColorIntensity; float4 lightRegion; };
struct Varying { float4 position [[position]]; float3 world; float3 normal; float4 color; float material; float2 uv; };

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
    float3 n = meshVertex.normal.xyz;
    Varying out;
    out.position = camera.viewProjection * float4(world, 1.0);
    out.world = world;
    out.normal = float3(cs*n.x-sn*n.z,n.y,sn*n.x+cs*n.z);
    out.color = prop.color;
    out.material = prop.scaleMaterial.w;
    out.uv = meshVertex.texcoord.xy;
    return out;
}

static float4 shade_street(Varying in, constant Camera &camera, bool hdr, float3 sampledColor) {
    const float3 light = normalize(float3(-0.64, 0.74, 0.33));
    float3 n = normalize(in.normal);
    float diffuse = max(0.0, dot(n, light));
    float noise = fract(sin(dot(floor(in.world.xz * 120.0), float2(17.331, 89.137))) * 4317.15);
    float grain = in.material < 1.5 ? mix(0.87, 1.10, noise) : 1.0;
    float3 base = in.color.rgb * sampledColor * grain;
    float3 v = normalize(camera.eye.xyz - in.world);
    float specular = pow(max(0.0, dot(n, normalize(light + v))), 34.0);
    float3 lit = base * (0.40 + 0.67 * diffuse) + float3(0.96,0.79,0.66)*specular*(in.material == 3.0 ? 0.30 : 0.038);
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
    float fog = smoothstep(28.0, 122.0, distance(in.world, camera.eye.xyz));
    return float4(mix(lit, float3(0.53, 0.65, 0.68), fog), 1.0);
}

fragment float4 street_fragment(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]]) {
    return shade_street(in, camera, false, float3(1));
}

fragment float4 street_fragment_hdr(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]]) {
    return shade_street(in, camera, true, float3(1));
}


fragment float4 street_fragment_textured(Varying in [[stage_in]], constant Camera &camera [[buffer(0)]],
                                         texture2d<float> baseColor [[texture(0)]]) {
    constexpr sampler uvSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    return shade_street(in, camera, false, baseColor.sample(uvSampler, in.uv).rgb);
}
