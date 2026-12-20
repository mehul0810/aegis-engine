#include <metal_stdlib>
using namespace metal;

// Opt-in triangle and single-sheet reference. All points are in the same bounded local
// frame. The host validates buffer extents and indices before dispatch.
namespace trace {
struct Scene {
    constant float4 *u;
    constant float4 *options;
    device const float4 *nodes;
    device const float4 *triangles;
    device const float4 *materials;
    device const uchar4 *texels;
};

struct Hit {
    float distance;
    float2 bary;
    int triangle;
    float transmission;
};

// Preorder escape indices point past the whole subtree. No traversal stack
// or recursion. Shadow queries stop at the first blocker inside the segment.
static Hit closest(thread const Scene &scene, float3 origin, float3 dir,
                   float nearT, float farT, bool shadow) {
    Hit best = {farT, float2(0), -1, 1};
    bool blend = scene.options[5].x > 0;
    float crossed[8];
    uint layers = 0;
    uint count = min(uint(scene.u[7].x), 32767u);
    bool3 parallel = abs(dir) < 1e-10f;
    float3 inverse = 1.f / select(dir, float3(1), parallel);
    uint index = 0;
    while (index < count) {
        float4 lo = scene.nodes[2*index];
        float4 hi = scene.nodes[2*index+1];
        float3 a = (lo.xyz-origin)*inverse;
        float3 b = (hi.xyz-origin)*inverse;
        float3 entry = select(min(a,b),float3(nearT),parallel);
        float3 exitT = select(max(a,b),float3(best.distance),parallel);
        float first = max(nearT,max(entry.x,max(entry.y,entry.z)));
        float last = min(best.distance,min(exitT.x,min(exitT.y,exitT.z)));
        if (any(parallel & ((origin < lo.xyz) | (origin > hi.xyz))) ||
            first > last + 1e-6f * abs(last)) {
            index = max(index+1, uint(lo.w));
            continue;
        }
        ++index;
        if (hi.w < 0.f) continue;
        int id = int(hi.w);
        device const float4 *tri = scene.triangles + id*8;
        float opacity = blend ? tri[2].w : 1.f;
        if (opacity == 0.f) continue;
        float3 e1 = tri[1].xyz-tri[0].xyz, e2 = tri[2].xyz-tri[0].xyz;
        float3 h = cross(dir,e2);
        float det = dot(h,e1);
        if (abs(det) < 1e-12f) continue;
        float3 s = origin-tri[0].xyz;
        float u = dot(s,h)/det;
        if (u < 0 || u > 1) continue;
        float3 q = cross(s,e1);
        float v = dot(dir,q)/det;
        if (v < 0 || u+v > 1) continue;
        float t = dot(e2,q)/det;
        if (t < nearT || t >= farT || t > best.distance) continue;
        // A shadow segment only needs the product of transmissions. Keep
        // distances to avoid counting a shared triangle edge twice.
        if (shadow && opacity < 1.f) {
            bool duplicate = false;
            for (uint j = 0; j < layers; ++j)
                duplicate |= crossed[j] == t;
            if (duplicate) continue;
            if (layers < 8) {
                crossed[layers++] = t;
                best.transmission *= 1.f-opacity;
                continue;
            }
            // Treat excess coverage as opaque.
        }
        if (t < best.distance || (blend && opacity == 1.f)) {
            best = Hit{t,float2(u,v),id,0};
            if (shadow) break;
        }
    }
    return best;
}

static float4 fetch(device const uchar4 *texels, uint index, bool srgb) {
    float4 c = float4(texels[index]) / 255.f;
    if (srgb) c.rgb = select(c.rgb/12.92f, pow((c.rgb+0.055f)/1.055f,float3(2.4f)),
                             c.rgb > 0.04045f);
    return c;
}

// Bilinear clamp at mip zero. Decode color before interpolation.
static float4 sampleMap(device const uchar4 *texels, float4 map, float2 uv, bool srgb) {
    if (map.x < 0) return float4(1);
    float2 point = clamp(uv*map.yz-0.5f,float2(0),map.yz-1.f);
    uint2 low = uint2(point), high = min(low+1u,uint2(map.yz)-1u);
    uint a = uint(map.x)+low.y*uint(map.y), b = uint(map.x)+high.y*uint(map.y);
    float2 w = fract(point);
    return mix(mix(fetch(texels,a+low.x,srgb),fetch(texels,a+high.x,srgb),w.x),
               mix(fetch(texels,b+low.x,srgb),fetch(texels,b+high.x,srgb),w.x),w.y);
}

struct Surface {
    float3 position, normal, face, albedo, f0, emission;
    float alpha, metallic;
};

static Surface resolve(thread const Scene &scene, Hit hit, float3 origin, float3 dir) {
    device const float4 *tri = scene.triangles + hit.triangle*8;
    device const float4 *mat = scene.materials + uint(tri[0].w)*4;
    float3 weights = float3(1-hit.bary.x-hit.bary.y,hit.bary);
    float2 uv = tri[6].xy*weights.x + tri[6].zw*weights.y + tri[7].xy*weights.z;
    float3 face = normalize(cross(tri[1].xyz-tri[0].xyz, tri[2].xyz-tri[0].xyz));
    if (dot(face,dir)>0) face = -face;
    float3 normal = tri[3].xyz*weights.x + tri[4].xyz*weights.y + tri[5].xyz*weights.z;
    if (dot(normal,face)<0) normal = -normal;
    normal = dot(normal,-dir)>1e-5f ? normalize(normal) : face;
    float3 base = mat[0].rgb*sampleMap(scene.texels,mat[2],uv,true).rgb;
    float4 data = sampleMap(scene.texels,mat[3],uv,false);
    float wet = saturate(normal.y)*scene.u[6].w*(scene.u[8].z > 0 ? data.a : 1.f);
    float film = wet*scene.u[8].w;
    float metal = mat[0].w*data.b;
    float rough = mix(max(0.08f,mat[1].w*data.g*(1.f-0.55f*(wet-film))),0.14f,film);
    base *= 1.f-0.3f*wet*(1-metal);
    float3 f0 = mix(float3(mix(0.04f,0.0204f,film)),base,metal);
    return {origin+hit.distance*dir,normal,face,base*(1-metal),f0,mat[1].xyz,rough*rough,metal};
}

static float3 fresnel(float3 f0, float cosine) {
    return f0 + (1.f-f0)*pow(1.f-saturate(cosine),5.f);
}

static float smith(float cosine, float alpha2) {
    return cosine + sqrt(alpha2+(1-alpha2)*cosine*cosine);
}

static float3 offsetPoint(Surface s) {
    float3 p = abs(s.position);
    float3 bias = max(0.0001f,p*1e-6f);
    return s.position + s.face*bias;
}

// Camera clipping applies only to primary visibility. The root diagonal
// covers all pairs of points in the submitted scene.
static float transportRange(thread const Scene &scene) {
    return length(scene.nodes[1].xyz - scene.nodes[0].xyz) + 1.f;
}

// Match the raster sheet's two parallel interfaces, neutral absorption
// and centered opening. RGB carries reflected radiance; W is transmission.
// The analytic sheet lies outside the BVH, including on environment misses.
static float sheetReflectance(float cosine) {
    float f = 0.04f + 0.96f * powr(1.f - saturate(abs(cosine)), 5.f);
    return 2.f*f/(1.f+f);
}

static float4 pane(thread const Scene &scene, float3 origin, float3 dir,
                   float nearT, float farT) {
    const float4 clear = float4(0,0,0,1);
    if (scene.options[0].z == 0 || abs(dir.z) < 1e-10f) return clear;
    constant float4 *sheet = scene.options + 1;
    float t = (sheet[0].z - origin.z) / dir.z;
    if (t < nearT || t >= farT) return clear;
    float2 p = origin.xy + t * dir.xy;
    if (any(p < sheet[0].xy) || any(p > sheet[1].xy)) return clear;
    float span = sheet[1].x - sheet[0].x;
    if (abs(2.f*(p.x - sheet[0].x) - span) < span*sheet[0].w) return clear;
    float film = sheetReflectance(dir.z);
    float3 sky = mix(sheet[3].rgb, sheet[2].rgb, smoothstep(-0.15f,0.22f,dir.y));
    return float4(scene.u[7].w > 0.f ? sky*film : float3(0), (1.f-film)*(1.f-sheet[1].w));
}

// Offset the primitive ordinal by the scene triangle cap for rays
// crossing glass, keeping aperture and glazed histories disjoint.
static float identity(thread const Scene &scene, Hit hit, float transmission) {
    return scene.triangles[8*hit.triangle+1].w + (transmission < 1.f ? 16384.f : 0.f);
}

// Directional, point and spot sources. Secondary hits return diffuse and
// emission only, avoiding recursive glossy paths and point-source fireflies.
static float3 direct(thread const Scene &scene, Surface s, float3 view, bool glossy) {
    constant float4 *u = scene.u;
    float3 result = s.emission;
    float nv = saturate(dot(s.normal,view));
    float a2 = s.alpha*s.alpha;
    uint count = min(uint(u[5].w),32u);
    float3 start = offsetPoint(s);
    for (uint i = 0; i <= count; ++i) {
        float3 l = u[4].xyz, energy = u[5].rgb*u[4].w;
        float limit = transportRange(scene);
        if (i > 0) {
            constant float4 *light = u + 9 + (i-1)*4;
            float3 delta = light[0].xyz-start;
            float d2 = dot(delta,delta), r2 = light[0].w*light[0].w;
            if (d2 >= r2 || d2 <= 1e-10f) continue;
            limit = sqrt(d2);
            l = delta/limit;
            float fade = 1.f-d2/r2;
            float intensity = light[1].w*fade*fade/(1.f+d2);
            if (light[2].w >= 0.f)
                intensity *= smoothstep(light[2].w,light[3].x,dot(-l,light[2].xyz));
            energy = light[1].rgb * intensity;
        }
        float nl = saturate(dot(s.normal,l));
        if (nl <= 0 || dot(s.face,l) <= 0 || !any(energy > 0.f)) continue;
        Hit blocker = closest(scene,start,l,0.00001f,limit-0.0002f,true);
        if (blocker.triangle >= 0) continue;
        energy *= blocker.transmission;
        energy *= pane(scene,start,l,0.00001f,i == 0 ? 1e12f : limit).w;
        float3 h = normalize(view+l);
        float3 f = fresnel(s.f0,dot(view,h));
        float3 brdf = (1.f-f)*s.albedo/M_PI_F;
        if (glossy) {
            float nh = saturate(dot(h,s.normal));
            float d = nh*nh*(a2-1.f)+1.f;
            brdf += f*a2/(M_PI_F*d*d*smith(nv,a2)*smith(nl,a2));
        }
        result += energy*nl*brdf;
    }
    return result;
}

static float rand01(uint seed) {
    seed ^= seed >> 16;
    seed *= 0x7feb352du;
    seed ^= seed >> 15;
    seed *= 0x846ca68bu;
    seed ^= seed >> 16;
    return float(seed >> 8)*(1.f/16777216.f);
}

static float3x3 surfaceFrame(float3 normal) {
    float3 axis = abs(normal.z)<0.99f ? float3(0,0,1) : float3(0,1,0);
    float3 tangent = normalize(cross(axis,normal));
    return float3x3(tangent,cross(normal,tangent),normal);
}

static float3 cosineRay(float3x3 basis, float2 xi) {
    float angle = 2.f*M_PI_F*xi.x;
    return basis*float3(sqrt(xi.y)*float2(cos(angle),sin(angle)),sqrt(1.f-xi.y));
}

// Coverage compositing on arbitrary triangles. Resolve each ray in depth
// order, never drawing through the ninth nonzero layer. Only the opaque
// endpoint receives additional shadow and bounce rays. The eight foreground
// samples use emission and a diffuse + Fresnel environment approximation.
static Hit composite(thread const Scene &scene, float3 origin, float3 dir,
                     float nearT, float farT, thread float4 &front, thread Hit &first) {
    front = float4(0,0,0,1);
    Hit hit = closest(scene,origin,dir,nearT,farT,false);
    first = hit;
    if (scene.options[5].x == 0) return hit;
    for (uint i = 0; i < 8 && hit.triangle >= 0; ++i) {
        float opacity = scene.triangles[8*hit.triangle+2].w;
        if (opacity >= 1.f) break;
        Surface s = resolve(scene,hit,origin,dir);
        float3 f = fresnel(s.f0,dot(s.normal,-dir));
        float3 layer = s.emission + scene.u[6].rgb * ((1.f-f)*s.albedo + (scene.u[7].w > 0 ? f : float3(0)));
        front.rgb += front.w*opacity*layer;
        front.w *= 1.f-opacity;
        // A shared diagonal is one intersection. At coincident depth an
        // opaque triangle wins in closest(), so the next layer stays hidden.
        nearT = as_type<float>(as_type<uint>(hit.distance) + 1u);
        hit = closest(scene,origin,dir,nearT,farT,false);
    }
    return hit;
}

// Only the diffuse path can continue to a second vertex. Account for
// transmission and emission at each segment before advancing throughput.
static float3 incident(thread const Scene &scene, Surface s, float3 dir,
                       uint depth, float2 nextSample) {
    float3 radiance = 0, throughput = 1;
    for (uint i = 0; i < min(depth,2u); ++i) {
        if (dot(s.face,dir) <= 0) break;
        float3 start = offsetPoint(s);
        float4 front;
        Hit first;
        Hit hit = composite(scene,start,dir,0.00001f,transportRange(scene),front,first);
        radiance += throughput*front.rgb;
        throughput *= front.w;
        float4 glass = pane(scene,start,dir,0.00001f,hit.triangle < 0 ? 1e12f : hit.distance);
        radiance += throughput*glass.rgb;
        throughput *= glass.w;
        if (hit.triangle < 0) {
            radiance += throughput*scene.u[6].rgb;
            break;
        }
        s = resolve(scene,hit,start,dir);
        radiance += throughput*direct(scene,s,-dir,false);
        if (i+1 >= depth) break;
        throughput *= s.albedo*(1.f-fresnel(s.f0,dot(s.normal,-dir)));
        if (!any(throughput > 0.f)) break;
        dir = cosineRay(surfaceFrame(s.normal),nextSample);
    }
    return radiance;
}

// Stable history guide independent of stochastic GGX samples. A miss
// has no position and uses a negative ID (-2 through glass, -1 otherwise).
static float4 mirrorGuide(thread const Scene &scene, Surface s, float3 dir) {
    if (dot(s.face,dir) <= 0) return float4(0);
    float3 start = offsetPoint(s);
    Hit hit = closest(scene,start,dir,0.00001f,transportRange(scene),false);
    if (hit.triangle >= 0 && scene.options[5].x > 0 && scene.triangles[8*hit.triangle+2].w < 1.f)
        return float4(0,0,0,-3.f); // Mixed reflected depths reject history.
    float transmission = pane(scene,start,dir,0.00001f,hit.triangle < 0 ? 1e12f : hit.distance).w;
    if (hit.triangle < 0) return float4(0,0,0,transmission < 1.f ? -2.f : -1.f);
    return float4(start + hit.distance*dir, identity(scene,hit,transmission));
}

// GGX visible-normal sampling. Stretch the view, sample the projected
// hemisphere, then transform the sampled normal back to the shading frame.
static float3 microNormal(float3 view, float alpha, float2 sampleUV) {
    float3 v = normalize(float3(view.xy*alpha,view.z));
    float3 t = dot(v.xy,v.xy)>1e-8f ? normalize(float3(-v.y,v.x,0)) : float3(1,0,0);
    float angle = 2.f*M_PI_F*sampleUV.x;
    float2 disk = sqrt(sampleUV.y)*float2(cos(angle),sin(angle));
    disk.y = mix(sqrt(max(0.f,1.f-disk.x*disk.x)),disk.y,0.5f*(1.f+v.z));
    float3 m = t*disk.x + cross(v,t)*disk.y + v*sqrt(max(0.f,1.f-dot(disk,disk)));
    return normalize(float3(m.xy*alpha,max(0.f,m.z)));
}
} // namespace trace

kernel void scene_trace(constant float4 *u [[buffer(0)]],
                        device const float4 *nodes [[buffer(1)]],
                        device const float4 *triangles [[buffer(2)]],
                        device const float4 *materials [[buffer(3)]],
                        device const uchar4 *texels [[buffer(4)]],
                        device const float4 *previousTriangles [[buffer(5)]],
                        texture2d<float,access::write> previousPosition [[texture(6)]],
                        texture2d<float,access::write> color [[texture(0)]],
                        texture2d<float,access::write> surface [[texture(1)]],
                        texture2d<float,access::write> irradiance [[texture(2)]],
                        texture2d<float,access::write> weight [[texture(3)]],
                        texture2d<float,access::write> reflection [[texture(4)]],
                        texture2d<float,access::write> guide [[texture(5)]],
                        uint2 pixel [[thread_position_in_grid]]) {
    using namespace trace;
    constant float4 *options = u + 9 + 4*min(uint(u[5].w),32u);
    pixel.y += uint(options[0].w);
    uint2 size(color.get_width(),color.get_height());
    if (any(pixel >= size)) return;
    Scene scene = {u,options,nodes,triangles,materials,texels};
    float2 ndc = ((float2(pixel)+0.5f+u[8].xy)/float2(size)*2.f-1.f);
    float3 dir = normalize(u[3].xyz + u[1].xyz*ndc.x*u[1].w - u[2].xyz*ndc.y*u[2].w);
    float projection = max(dot(dir,u[3].xyz),1e-6f);
    float4 front;
    Hit first;
    Hit hit = composite(scene,u[0].xyz,dir,u[0].w/projection,u[3].w/projection,front,first);
    // A transparent stack cannot be reprojected from its last depth alone.
    bool mixed = front.w < 1.f;
    // Smooth transparent foreground receives one non-recursive scene
    // reflection. Keep deeper layers and indirect rays on the environment.
    if (mixed && u[7].w > 0.f) {
        Surface window = resolve(scene,first,u[0].xyz,dir);
        if (window.alpha < 0.015f && window.metallic == 0.f) {
            float3 r = reflect(dir,window.normal);
            float film = sheetReflectance(dot(-dir,window.normal));
            float3 image = incident(scene,window,r,1,float2(0));
            // Replace only the covered front layer's environment term.
            // Coverage approaching zero must also remove its reflection.
            float coverage = triangles[8*first.triangle+2].w;
            float3 f = fresnel(window.f0,dot(-dir,window.normal));
            float3 environment = u[6].rgb*((1.f-f)*window.albedo + f);
            front.rgb += coverage * film * (image-environment);
        }
    }
    float4 old = 0;
    if (options[5].z > 0 && hit.triangle >= 0 && !mixed) {
        device const float4 *tri = previousTriangles + 8*hit.triangle;
        old = float4(tri[0].xyz*(1-hit.bary.x-hit.bary.y) + tri[1].xyz*hit.bary.x + tri[2].xyz*hit.bary.y,1);
    }
    previousPosition.write(old,pixel);
    float4 glass = pane(scene,u[0].xyz,dir,u[0].w/projection,hit.distance);
    // A primary pane can reflect a source outside the camera frustum.
    // After reflection the ray points away from this single sheet.
    float4 guideHit = 0;
    if (glass.w < 1.f && u[7].w > 0.f) {
        float t = (options[1].z - u[0].z) / dir.z;
        float3 point = u[0].xyz + t*dir;
        float3 reflectedDir = float3(dir.xy,-dir.z);
        float reach = length(point-nodes[0].xyz) + transportRange(scene);
        Hit other = closest(scene,point,reflectedDir,0.0001f,reach,false);
        if (other.triangle >= 0) {
            Surface image = resolve(scene,other,point,reflectedDir);
            glass.rgb = sheetReflectance(dir.z)*direct(scene,image,-reflectedDir,false);
            guideHit = float4(image.position,identity(scene,other,1.f));
        } else {
            guideHit.w = -1.f;
        }
    }
    glass.rgb = front.rgb + front.w*glass.rgb;
    glass.w *= front.w;
    if (hit.triangle < 0) {
        color.write(float4(glass.rgb + glass.w*u[6].rgb,1),pixel);
        guide.write(float4(0),pixel);
        surface.write(float4(0,0,0,glass.w < 1.f ? -1.f : 0.f),pixel);
        irradiance.write(float4(0),pixel);
        weight.write(float4(0),pixel);
        reflection.write(float4(0),pixel);
        return;
    }
    Surface s = resolve(scene,hit,u[0].xyz,dir);
    float3 view = -dir;
    float3 result = glass.rgb + glass.w*direct(scene,s,view,true);
    float3x3 basis = surfaceFrame(s.normal);
    uint seed = 4u*(pixel.y*size.x+pixel.x);
    float2 shift = u[7].y * float2(0.754877666f,0.569840296f);
    float3 incoming = 0, reflected = 0;
    float3 diffuse = s.albedo*(1.f-fresnel(s.f0,dot(s.normal,view)));
    uint bounces = min(uint(options[0].x),2u);
    bool sampled = bounces > 0 && any(s.albedo > 0.f);
    if (sampled) {
        float2 xi = fract(float2(rand01(seed),rand01(seed+1))+shift);
        float2 next = fract(float2(rand01(seed ^ 0x941b71e7u),rand01(seed ^ 0x44ef31b2u))
                            + u[7].y*float2(0.41421356f,0.73205081f));
        incoming = incident(scene,s,cosineRay(basis,xi),bounces,next);
    }
    uint samples = u[7].w > 0.f ? min(uint(options[0].y),4u) : 0u;
    if (samples > 0) {
        float2 xi = fract(float2(rand01(seed+2),rand01(seed+3))+shift);
        // Stratify the visible-normal disk in both angle and squared
        // radius. Keep the original single-sample sequence for the baseline.
        for (uint i = 0; i < samples; ++i) {
            float2 uv = samples == 4 ? fract(xi + 0.5f*float2(i&1u,i>>1)) : xi;
            // Latin hypercube: cover four distinct azimuth and radius
            // strata rather than sharing two radii across opposing rays.
            if (options[5].y > 0 && samples == 4)
                uv = fract(xi + 0.25f*float2(i,(i*2u+i/2u)%4u));
            float3 h = basis*microNormal(transpose(basis)*view,s.alpha,uv);
            float3 l = reflect(dir,h);
            float nl = dot(s.normal,l);
            if (nl > 0)
                reflected += fresnel(s.f0,dot(view,h))*(2.f*nl/smith(nl,s.alpha*s.alpha))
                             *incident(scene,s,l,1,float2(0));
        }
        reflected *= glass.w/float(samples);
        if (samples == 4 && glass.w == 1.f && s.alpha < 0.1f)
            guideHit = mirrorGuide(scene,s,reflect(dir,s.normal));
    }
    guide.write(guideHit,pixel);
    irradiance.write(float4(clamp(incoming,0.f,65504.f),sampled ? 1.f : 0.f),pixel);
    weight.write(float4(glass.w*diffuse,s.alpha),pixel);
    // Negative metal guide marks a uniform tint. Textured metals cannot
    // share filtered radiance just because their diffuse weight matches.
    device const float4 *mat = materials + 4*uint(triangles[hit.triangle*8].w);
    bool uniformMetal = options[5].y > 0 && s.metallic > 0 && mat[2].x < 0 &&
                        mat[3].y <= 1 && mat[3].z <= 1 && s.alpha >= 0.1f;
    reflection.write(float4(clamp(reflected,0.f,65504.f),uniformMetal ? -1.f : s.metallic),pixel);
    color.write(float4(clamp(result,0.f,65504.f),1),pixel);
    surface.write(float4(s.position,mixed ? -1.f-identity(scene,hit,1.f) : identity(scene,hit,glass.w)),pixel);
}

// Filter incident light before applying the receiver texture. Keep direct
// shadows, emission and smooth reflections at their original pixel.
kernel void scene_trace_filter(constant float4 *settings [[buffer(0)]],
                               texture2d<float,access::read> directLight [[texture(0)]],
                               texture2d<float,access::read> hits [[texture(1)]],
                               texture2d<float,access::read> incoming [[texture(2)]],
                               texture2d<float,access::read> weights [[texture(3)]],
                               texture2d<float,access::read> reflected [[texture(4)]],
                               texture2d<float,access::write> output [[texture(5)]],
                               uint2 p [[thread_position_in_grid]]) {
    float4 options = settings[0];
    bool denoise = settings[1].y > 0;
    int2 extent(output.get_width(),output.get_height());
    if (any(int2(p) >= extent)) return;
    float id = hits.read(p).w;
    float4 receiver = weights.read(p);
    // Accumulate differences to preserve constant illumination exactly.
    float3 centerDiffuse = incoming.read(p).rgb;
    float3 centerGlossy = reflected.read(p).rgb;
    float3 diffuse = 0, glossy = 0;
    float dw = 1, gw = 1;
    if ((id > 0 || (denoise && id < -1.f)) && options.y > 0) {
        for (int y = -2; y <= 2; ++y) {
            for (int x = -2; x <= 2; ++x) {
                int2 q = int2(p) + int2(x,y);
                if ((x == 0 && y == 0) || any(q < 0) || any(q >= extent)) continue;
                uint2 tap = uint2(q);
                if (hits.read(tap).w != id) continue;
                float w = 1.f / (1.f + 0.4f * float(x*x+y*y));
                float4 neighbor = incoming.read(tap);
                if (neighbor.w > 0) {
                    diffuse += (neighbor.rgb - centerDiffuse) * w;
                    dw += w;
                }
                // The specular component already includes transmission.
                // A common endpoint cannot identify the foreground stack.
                if (id < 0.f) continue;
                // Diffuse similarity cannot distinguish two colored metals.
                if (reflected.read(p).w < 0.f && reflected.read(tap).w < 0.f) {
                    glossy += (reflected.read(tap).rgb - centerGlossy) * w;
                    gw += w;
                    continue;
                }
                if (reflected.read(p).w > 0.f || reflected.read(tap).w > 0.f ||
                    !any(receiver.rgb > 0.f) || !any(weights.read(tap).rgb > 0.f)) continue;
                float4 other = weights.read(tap);
                float4 diff = abs(other-receiver);
                if (max(max(diff.x,diff.y),max(diff.z,diff.w)) > 0.04f) continue;
                if (receiver.w < 0.1f) {
                    // Leave sharp mirrors untouched. Restrict glossy smoothing
                    // to nearby taps with similar radiance and surface finish.
                    if (!denoise || receiver.w < 0.015f || x*x+y*y > 2 || diff.w > 0.008f) continue;
                    float3 value = reflected.read(tap).rgb;
                    float3 contrast = abs(value-centerGlossy)/(value+centerGlossy+0.04f);
                    w *= 1.f/(1.f+6.f*dot(contrast,contrast));
                }
                glossy += (reflected.read(tap).rgb - centerGlossy) * w;
                gw += w;
            }
        }
    }
    float3 color = directLight.read(p).rgb + receiver.rgb * (centerDiffuse + diffuse/dw)
                 + centerGlossy + glossy/gw;
    output.write(float4(clamp(color,0.f,65504.f),1),p);
}
