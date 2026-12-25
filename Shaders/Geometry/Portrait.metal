// The source-only multipart path concatenates the two verified resources.
// The standalone shader check instead resolves the same dependency here.
#ifndef AEGIS_PORTRAIT_WITH_STREET
#include "Street.metal"
#endif

// One pore per small jittered cell. Decay to the baked map before a
// cell becomes subpixel. The field is attached to the animated UVs,
// not to the screen, and goes smoothly to zero at each cell border.
static float pore_height(float2 uv) {
    float2 cell = floor(uv);
    float2 seed = fract(cell * float2(.1031f, .11369f));
    seed += dot(seed,seed.yx+19.19f);
    float2 jitter = fract((seed+seed.yx)*seed) - .5f;
    float2 d = fract(uv)-.5f-.43f*jitter;
    float pit = saturate(1.0f-dot(d,d)*(21.0f+12.0f*jitter.y));
    float density = fract(dot(jitter, float2(17.13f,31.79f)));
    return pit*pit*smoothstep(.16f,.9f,density);
}

// A matte-to-oily roughness field in alpha. Its fine-scale variation also
// perturbs the normal. Use the primitive's own UV derivatives at silhouettes.
static float4 skin_response(SkinSurface surface, constant Camera &camera, constant float4 *environment,
                            constant float4 *profile, texture2d<float> map, sampler s, float visibility) {
    Varying p = surface.center();
    float4 g = surface.gradients();
    float4 texel = sample_mapped(map, s, p.uv, &g);
    float3 n = environment_normal(p.normal);
    float3 v = environment_normal(camera.eye.xyz - p.world);
    // The UV gradients refer to screen X and Y, including camera roll.
    float4x4 rows = transpose(camera.viewProjection);
    float3 across = environment_normal(rows[0].xyz);
    float3 up = environment_normal(rows[1].xyz);
    float4 neighbors = float4(sample_mapped(map, s, p.uv + g.xy, &g).a,
                              sample_mapped(map, s, p.uv - g.xy, &g).a,
                              sample_mapped(map, s, p.uv + g.zw, &g).a,
                              sample_mapped(map, s, p.uv - g.zw, &g).a);
    float dx = neighbors.x - neighbors.y;
    float dy = neighbors.z - neighbors.w;
    // Broaden unresolved highlights even when opposing slopes cancel.
    // Use the existing taps and bound the influence of atlas discontinuities.
    float4 residual = neighbors - texel.a;
    float variance = min(0.025f, 0.25f * dot(residual, residual));
    float2 frequency = float2(map.get_width(),map.get_height()) * 2.45f;
    float4 footprint = g * frequency.xyxy;
    float amount = (1-smoothstep(.18f,.56f,max(length(footprint.xy),length(footprint.zw))))
                 * smoothstep(.36f,.55f,texel.a);
    if (map.get_width() >= 512 && map.get_height() >= 512 && amount > 0) {
        // Rotate the field away from the atlas axes. Larger creases
        // still come from the baked roughness chart.
        float2x2 turn = float2x2(float2(.8f,.6f),float2(-.6f,.8f));
        float2 uv = turn * (p.uv * frequency);
        footprint = float4(turn * footprint.xy, turn * footprint.zw);
        float pit = pore_height(uv);
        float2 tilt = float2(pore_height(uv+footprint.xy)-pore_height(uv-footprint.xy),
                             pore_height(uv+footprint.zw)-pore_height(uv-footprint.zw));
        dx += .24f * tilt.x * amount;
        dy += .24f * tilt.y * amount;
        texel.rgb *= 1.0f - .16f*pit*amount;
        // Keep the resolved pore floor more matte than the surrounding oil film.
        texel.a = saturate(texel.a + .075f * pit * amount);
    }
    float3 slope = clamp(dx * across - dy * up, -0.22f, 0.22f);
    n = normalize(n + 0.25f * slope * smoothstep(0.12f, 0.55f, dot(v,n)));
    // Keep the broad skin lobe distinct from a fine oil film. Fade the
    // second lobe at unresolved roughness transitions, including atlas seams.
    float rough = clamp(texel.a + .035f, .39f, .85f);
    rough = sqrt(rough * rough + variance);
    float oil = (1.0f - smoothstep(.36f, .58f, texel.a))
              * (1.0f - smoothstep(.06f, .25f, length(float2(dx,dy))));
    return shade_material_normal(p, camera, float2(0, rough), texel.rgb, n, visibility,
                                 float3(0), float3(0), false, environment, float3(0), float2(.075f * oil, sqrt(.29f * .29f + variance)), profile);
}

fragment float4 portrait_skin(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float4 *profile [[buffer(9)]],
        texture2d<float> map [[texture(0)]], sampler s [[sampler(0)]]) {
    return skin_response(surface, camera, environment, profile, map, s, 1.0f);
}

// The posed character already casts into this map. Bias the sample origin
// away from the skin and use a small weighted kernel for the studio key.
// Retain indirect light and the local rim. No extra pass or temporal state.
fragment float4 portrait_skin_receiver(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float4 *profile [[buffer(9)]],
        constant float4x4 &projection [[buffer(3)]], constant float4 &parameters [[buffer(4)]],
        depth2d<float> depth [[texture(3)]],
        texture2d<float> map [[texture(0)]], sampler s [[sampler(0)]]) {
    float3 n = environment_normal(surface.normal);
    float3 world = surface.world + n * (1.8f * parameters.z);
    float3 p = shadow_position(world, projection);
    float2 uv = shadow_uv(p);
    float occlusion = 0;
    if (all(uv >= 0) && all(uv <= 1) && p.z >= 0 && p.z <= 1) {
        constexpr sampler compare(coord::normalized, address::clamp_to_edge,
                                  filter::linear, compare_func::less_equal);
        float ref = p.z - parameters.x - parameters.z * parameters.y;
        for (int y=-2; y<=2; ++y) {
            for (int x=-2; x<=2; ++x) {
                float2 q = uv + float2(x,y) * parameters.w;
                if (all(q >= 0) && all(q <= 1)) {
                    float filterWeight = float((3-abs(x))*(3-abs(y))) / 81.0f;
                    occlusion += filterWeight * (1 - depth.sample_compare(compare,q,ref));
                }
            }
        }
    }
    return skin_response(surface, camera, environment, profile, map, s, 1.0f-saturate(occlusion));
}

// A glossy eye over an opaque iris. Approximate a broad rectangular source
// around the key. Its reflection moves with the view, gaze and light.
fragment float4 portrait_eye(
        constant float4 *pigmentMask [[buffer(10)]],
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float2 &factors [[buffer(1)]],
        constant float2 &coat [[buffer(8)]], texture2d<float> map [[texture(0)]],
        sampler s [[sampler(0)]]) {
    Varying p = surface.center();
    float4 g = surface.gradients();
    float3 n = environment_normal(p.normal);
    float3 v = environment_normal(camera.eye.xyz - p.world);
    float3 l = directionalLightDirection(camera, float3(0,0,1));
    // A shallow optical offset for the pigment under the corneal surface.
    // Constrain the displacement in UV space, fading it out at grazing angles
    // and on distant eyes. The lid occlusion and reflected key stay on top.
    float4x4 rows = transpose(camera.viewProjection);
    float3 across = environment_normal(rows[0].xyz);
    float3 up = environment_normal(rows[1].xyz);
    float3 slope = n - dot(n,v) * v;
    float footprint = max(length(g.xy), length(g.zw));
    float2 offset = g.xy * dot(slope,across) - g.zw * dot(slope,up);
    float resolved = (1 - smoothstep(.008f,.03f,footprint)) * smoothstep(.35f,.8f,dot(n,v));
    // Single-interface refraction. Convert the transmitted tangent to a
    // bounded atlas offset. The surface reflection stays on the unshifted lid.
    float nv = saturate(dot(n, v));
    constexpr float eta = 1.0f / 1.376f;
    float transmitted = sqrt(1.0f - eta * eta * (1.0f - nv * nv));
    float2 opticalUV = p.uv + offset * (.008f * resolved * eta / (transmitted * max(footprint, 1e-6f)));
    float4 pigment = sample_mapped(map, s, p.uv, &g);
    float3 albedo = sample_mapped(map, s, opticalUV, &g).rgb;
    // Attenuate bright scleral pigment beneath the lids. Keep dark iris
    // variation independent of the user's tint and separate from the glint.
    float sclera = smoothstep(.16f,.48f,dot(albedo,float3(.213f,.715f,.072f)));
    float lid = saturate(pigment.a);
    albedo *= mix(float3(1), float3(.91f,.86f,.83f), sclera) * (.72f + .28f * lid);
    if (pigmentMask[1].y > 0) {
        float4 centers = pigmentMask[0];
        float radius = min(distance(opticalUV, centers.xy), distance(opticalUV, centers.zw));
        float2 bounds = pigmentMask[1].xy;
        float edge = min(0.006f, 0.25f * (bounds.y - bounds.x));
        float amount = smoothstep(bounds.x, bounds.x + edge, radius)
                     * (1 - smoothstep(bounds.y - edge, bounds.y, radius));
        albedo *= mix(float3(1), pigmentMask[2].rgb, amount);
    }
    float3 r = reflect(-v,n);
    float3 x = environment_normal(cross(abs(l.y) < 0.99f ? float3(0,1,0) : float3(1,0,0), l));
    float2 q = float2(dot(r,x),dot(r,cross(l,x)));
    float2 panel = q / float2(.104f,.078f);
    // Integrate the reflected key over the pixel footprint. Broaden each
    // axis separately and lower the peak so a small moving glint fades
    // instead of flashing at the full intensity of a resolved reflection.
    float2 px = dfdx(panel), py = dfdy(panel);
    float2 variance = (px * px + py * py) / 12.0f;
    float2 scale = rsqrt(1.0f + 6.0f * variance);
    float2 filtered = panel * scale;
    float energy = scale.x * scale.y;
    float area = (1 - smoothstep(.52f,1.25f,length(filtered))) * energy;
    float core = exp(-3.0f * dot(filtered,filtered)) * energy;
    // A dimmer return from the opposite side of the studio. Both
    // reflections move with the view and vanish when the key is off.
    float3 bounce = reflect(l,float3(1,0,0));
    float feather = pow(saturate(dot(r,bounce)),84.0f) * saturate(dot(n,v));
    float film = 0.025f + 0.975f * pow(1.0f - nv, 5.0f);
    float strength = saturate(dot(l,r)) * nv * coat.x * lid * min(2.0f, film / .025f);
    albedo *= 1.0f - coat.x * lid * film;
    float3 glint = directionalLightRadiance(camera, float3(0)) *
        ((.30f * area + .48f * core) * strength + .025f * feather * coat.x * lid);
    // Keep the broad dielectric lobe below the tear-film highlight.
    return shade_material_normal(p, camera, float2(factors.x, max(factors.y,.69f)), albedo, n, 1.0f, float3(0), float3(0),
                                 false, environment, glint, float2(coat.x * 0.042f * pigment.a, 0.32f));
}

// Straight-alpha cards use the same rejection in the color and depth draws.
static float4 fiber_sample(SkinSurface surface, texture2d<float> map) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear, max_anisotropy(8));
    float4 g = surface.gradients();
    float4 texel = sample_mapped(map, s, surface.center().uv, &g);
    if (texel.a < 0.31f) discard_fragment();
    return texel;
}

fragment void portrait_fiber_depth(SkinSurface surface [[stage_in]], texture2d<float> map [[texture(0)]]) {
    fiber_sample(surface, map);
}

fragment float4 portrait_fiber(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float2 &factors [[buffer(1)]],
        texture2d<float> map [[texture(0)]]) {
    float4 strand = fiber_sample(surface, map);
    Varying p = surface.center();
    float3 n = environment_normal(p.normal);
    float3 v = environment_normal(camera.eye.xyz - p.world);
    if (dot(n,v) < 0) n = -n;
    float3 highlight = float3(0);
    float3 l = directionalLightDirection(camera, float3(0,0,1));
    float3 h = environment_normal(l+v);
    // In the groom atlas the long axis follows v. Orient the sheen along
    // the authored lock, falling back to a matte strand at flat UVs.
    float4 g = surface.gradients();
    float4x4 rows = transpose(camera.viewProjection);
    float3 right = environment_normal(rows[0].xyz);
    float3 up = environment_normal(rows[1].xyz);
    // Lift the constant-U screen direction back into the card plane.
    // Multiply through by N.V to stay finite at grazing incidence.
    float3 projected = right * g.z + up * g.x;
    float3 tangent = projected * dot(n,v) - v * dot(projected,n);
    float t2 = dot(tangent,tangent);
    if (t2 > 1e-12f) {
        float th = dot(tangent * rsqrt(t2),h);
        float alignment = saturate(1-th*th);
        // Paired offsets keep the secondary lobe invariant on mirrored cards.
        float a = saturate(1.0f - (th + .16f) * (th + .16f));
        float b = saturate(1.0f - (th - .16f) * (th - .16f));
        float secondary = 0.5f * (pow(a, 18.0f) + pow(b, 18.0f));
        float sheen = pow(alignment,48.0f);
        float3 scatter = sqrt(saturate(strand.rgb)) * pow(alignment,9.0f);
        float visibility = saturate(dot(n,l)) * saturate(dot(n,h)) * smoothstep(.04f,.25f,dot(n,v));
        highlight = directionalLightRadiance(camera, float3(0)) * visibility * strand.a
                  * (.017f * sheen + .024f * scatter + .008f * sqrt(saturate(strand.rgb)) * secondary);
    }
    return shade_material_normal(p, camera, factors, strand.rgb, n, 1.0f, float3(0), float3(0),
                                 false, environment, highlight);
}

// A single bilinear lookup at the centre of each 2 x 2 block averages
// the four samples in linear space. Both render targets are sRGB.
vertex float4 portrait_resolve_vertex(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
}

fragment float4 portrait_resolve_fragment(float4 pixel [[position]],
                                           texture2d<float> image [[texture(0)]]) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return image.sample(s, 2.0f * pixel.xy / float2(image.get_width(),image.get_height()));
}
