// The source-only multipart path concatenates the two verified resources.
// The standalone shader check instead resolves the same dependency here.
#ifndef AEGIS_PORTRAIT_WITH_STREET
#include "Street.metal"
#endif

// The low bits identify the groom. The portrait path also needs the sign
// of the placement determinant to distinguish the two sides of a sheet.
constant uint portrait_mirrored = 0x80000000u;

// Only the serial multipart source library uses this vertex entry. The
// immutable bind stream occupies the otherwise unused tangent varying.
vertex Varying portrait_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
        const device Vertex *mesh [[buffer(0)]], const device SnapshotInstance *instances [[buffer(1)]],
        constant Camera &camera [[buffer(2)]], constant float4 &tint [[buffer(4)]],
        const device Vertex *bind [[buffer(5)]]) {
    Varying p = snapshot_transform(mesh[vid], instances[iid], camera, tint, float4(0,0,0,1));
    p.tangent = float4(bind[vid].point.xyz,bind[vid].texcoord.z);
    float3 normal = environment_normal(bind[vid].normal.xyz);
    p.grainXZ = normal.xy*normal.xy;
    // The multipart pass has no material index varying. Keep zero for
    // unbaked surfaces. A negative coverage also enables a local-light
    // horizon. The same sign applies to the entire skin partition.
    p.material = bind[vid].texcoord.w;
    // Bind data for a combed partition, never the albedo or opacity UV.
    if (bind[vid].point.w < 0) {
        float tag = -bind[vid].point.w;
        p.surface = uint(tag);
        if (tag >= 4.f) {
            // PortraitGroom derives both indices from validated edges of
            // this exact partition. Read the posed endpoints in local space.
            uint a = uint(tag - 4.f), b = uint(bind[vid].texcoord.z);
            float3 delta = mesh[b].point.xyz - mesh[a].point.xyz;
            float3 line = snapshot_rotate(delta * instances[iid].scale.xyz, instances[iid].orientation);
            float d2 = dot(line,line);
            // Fade a collapsed local chord before normalizing its direction.
            float density = smoothstep(1e-12f,1e-10f,dot(delta,delta));
            p.tangent = float4(d2 > 1e-20f && isfinite(d2) ? line * (density * rsqrt(d2)) : float3(0), 0);
            p.surface = 4;
        }
        p.grainXZ = float2(bind[vid].normal.w, bind[vid].texcoord.w);
        p.material = 0;
    }
    if (instances[iid].scale.w < 0) p.surface |= portrait_mirrored;
    return p;
}

// Expand only the colour footprint of explicitly paired strips. The other
// edge belongs to the same posed cross-section, including through a blink.
constant uint portrait_ribbon = 0x40000000u;

vertex Varying portrait_ribbon_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
        const device Vertex *mesh [[buffer(0)]], const device SnapshotInstance *instances [[buffer(1)]],
        constant Camera &camera [[buffer(2)]], constant float4 &tint [[buffer(4)]],
        const device Vertex *bind [[buffer(5)]], constant float2 &size [[buffer(6)]]) {
    SnapshotInstance instance = instances[iid];
    Varying p = snapshot_transform(mesh[vid], instance, camera, tint, float4(0,0,0,1));
    p.tangent = float4(bind[vid].point.xyz,0);
    p.surface = portrait_ribbon | (instance.scale.w < 0 ? portrait_mirrored : 0u);
    float4 q = snapshot_transform(mesh[vid ^ 1u], instance, camera, tint, float4(0,0,0,1)).position;
    // Leave clipping to the rasterizer if the pair straddles the eye.
    p.grainXZ = float2(0,-1);
    if (min(p.position.w,q.w) > 1e-6f) {
        float2 chord = (p.position.xy/p.position.w - q.xy/q.w) * (.5f*size);
        float length2 = dot(chord,chord);
        if (isfinite(length2)) {
            float width = sqrt(length2);
            float pad = smoothstep(0.f, .001f, width) * 1.5f;
            p.position.xy += chord * (pad / max(width, 1e-6f)) * (2.f / size) * p.position.w;
            float radius = .5f * width;
            // The shared varying is perspective-correct. Compensate for
            // reciprocal W so screen distances stay affine across the quad.
            p.grainXZ = float2((vid & 1u ? 1.f : -1.f) * (radius+pad), radius) * p.position.w;
        }
    }
    return p;
}

// Intersect the original projected interval with a one-pixel footprint.
// Convert across-strip distance to perpendicular distance on slanted strips.
static float ribbon_coverage(float2 span) {
    float scale = length(float2(dfdx(span.x),dfdy(span.x)));
    if (span.y < 0) return 1.f;
    if (!isfinite(scale) || scale < 1e-5f) return 0.f;
    // At grazing angles a perpendicular pixel may extend beyond both
    // padded edges. Normalize over the footprint we can actually draw.
    scale = min(scale, 3.f);
    return saturate(min(2.f*span.y/scale, .5f + (span.y-abs(span.x))/scale));
}

fragment float4 portrait_ribbon_solid(
        Varying p [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float2 &factors [[buffer(1)]], constant float4 *environment [[buffer(2)]],
        constant float4 &emissive [[buffer(7)]], constant float2 &coat [[buffer(8)]]) {
    float a = ribbon_coverage(p.grainXZ * p.position.w);
    float4 color = shade_material_normal(p, camera, factors, float3(1), normalize(p.normal), 1.f,
        float3(0), float3(0), false, environment, emissive.xyz, coat);
    return float4(color.rgb,a);
}

// Matches PortraitPlayer.Uniforms. A zero region preserves the original
// chart-only material, including its authored eye mask and opacity contract.
struct PortraitFit {
    float4 left, right, mouth, aperture;
    float4 expression, eyes, response, surface;
    float4 margins, negativeRotation, positiveRotation, creases, roots, textile;
    float4 chartOrigin, proportions, detail, optics, groom;
    uint chart;
    float browDensity;
    float eyeFinish;
};

static float3 portrait_side(float3 p, constant PortraitFit &fit) {
    return p.x < (fit.left.x + fit.right.x) * .5f ? fit.left.xyz : fit.right.xyz;
}

static float portrait_hash(float2 p) {
    float3 s = fract(p.xyx * float3(.1031f, .1030f, .0973f));
    s += dot(s, s.yzx + 33.33f);
    return fract((s.x + s.y) * s.z);
}

static float portrait_noise(float2 p) {
    float2 a = floor(p), b = fract(p);
    b = b*b*(3.f - 2.f*b);
    return mix(mix(portrait_hash(a), portrait_hash(a+float2(1,0)), b.x),
               mix(portrait_hash(a+float2(0,1)), portrait_hash(a+1), b.x), b.y);
}

static float soften(float d) { return exp2(-d*d); }

// Build a frame even when the UV chart is mirrored. A collapsed chart
// retains the geometric normal. Gradients are local to this primitive.
static float3 portrait_relief(float3 n, float3 dx, float3 dy, float4 g, float3 detail) {
    float det = g.x*g.w - g.z*g.y;
    float3 t = (dx*g.w - dy*g.y) * sign(det);
    t -= n * dot(n, t);
    float3 b = dy*g.x - dx*g.z;
    if (dot(t,t) < 1e-24f || abs(det) < 1e-14f) return n;
    t = normalize(t);
    float3 axis = cross(n,t);
    b = axis * sign(dot(axis,b)*det);
    return normalize(n + .75f * (t*detail.x + b*detail.y));
}

// Six samples in a constant physical neighbourhood. Two wavelength bands
// vary independently of the angular diffusion table. Ignore unpainted
// texels and large pigment discontinuities at chart boundaries.
static float3 portrait_scatter(texture2d<float> pigment, sampler s, float2 uv, float4 g,
                               float3 center, float2 metresPerPixel) {
    float2 span = min(float2(14), .00115f / max(metresPerPixel, 1e-6f));
    float2 dx = clamp(span.x * g.xy, -.009f, .009f);
    float2 dy = clamp(span.y * g.zw, -.009f, .009f);
    float3 sum = center, weight = float3(1);
    for (int i = 0; i < 6; ++i) {
        float angle = float(i)*2.399963f;
        float r = sqrt((float(i)+.5f) / 6.f);
        float2 q = uv + (dx * cos(angle) + dy * sin(angle)) * r;
        float4 t = sample_mapped(pigment, s, q, &g);
        t.rgb = saturate(t.rgb / max(t.a,.001f));
        float3 w = exp2(-r*r*float3(1.6f,4.5f,10.f)) * t.a;
        w *= 1 - smoothstep(.04f,.13f,length(t.rgb-center));
        sum += w*t.rgb;
        weight += w;
    }
    return mix(center, sum / weight, float3(.31f,.22f,.14f));
}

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

// A broad follicle and a finer, slanted network share a local grain.
// Off-axis, non-uniform spacing breaks rows without screen-space noise.
// Return cavity weight, relief in millimetres and local pigment variation.
static float3 skin_grain(float2 mm) {
    float warp = portrait_noise(mm*.78f);
    float2 st = float2(mm.x+.19f*mm.y,mm.y-.15f*mm.x);
    st += float2(.34f,-.28f)*(warp-.5f);
    float drift = portrait_noise(mm*.48f+19.f);
    float2 grid = st*float2(2.17f,1.93f)+float2(.37f,.65f)*(drift-.5f);
    float2 seed = floor(grid);
    float2 shift = float2(portrait_hash(seed),portrait_hash(seed.yx+9.3f))-.5f;
    float2 r = fract(grid)-.5f - shift*.51f;
    r.x += .23f*r.y;
    float depth = portrait_hash(seed+13.6f);
    float density = smoothstep(.19f,.87f,warp*.44f+drift*.56f);
    float pit = saturate(1-dot(r,r)*(33.f + 25.f*shift.x));
    pit = pit*pit*smoothstep(.25f,.98f,depth)*(.22f+.78f*density);
    float2 raised = st + float2(.18f,-.14f)*portrait_noise(st*1.43f);
    float fine = portrait_noise(raised*float2(2.82f,5.37f));
    float crosswise = portrait_noise(float2(.81f*st.x-.59f*st.y,.59f*st.x+.81f*st.y)*6.3f);
    float groove = .68f*(fine-.5f)+.32f*(crosswise-.5f);
    return float3(pit,.009f*pit+.011f*groove,groove);
}

// Interpolate squared bind normal components across each triangle. A
// grazing view or joint rotation cannot switch the projection at a seam.
static float3 portrait_grain(float3 rest, float2 weights) {
    float3 w = saturate(float3(weights,1.f-weights.x-weights.y));
    w *= w;
    return (skin_grain(rest.zy)*w.x + skin_grain(rest.xz)*w.y
          + skin_grain(rest.xy)*w.z) / max(.25f, w.x+w.y+w.z);
}

// Fixed in the undeformed head. Masks are scaled by the supplied eye
// spacing and mouth width. The upper and lower lips, oily T-zone, cheek,
// waterline and brow use independent colour, occlusion and surface response.
struct PortraitSkin {
    float3 color;
    float roughness, occlusion, oil, fold, medial, lips, lipRelief;
};

static PortraitSkin portrait_regions(float3 point, float4 texel, float footprint,
                                     constant PortraitFit &fit, float depthMask) {
    float3 eye = portrait_side(point,fit);
    float side = eye.x == fit.left.x ? -1.f : 1.f;
    float scale = 64.f / (fit.right.x-fit.left.x);
    float3 x = (point-(fit.right.xyz+fit.left.xyz)*.5f) * scale;
    float3 p = (point-eye) * scale;
    float2 q = float2(side*p.x,p.y);
    float detail = 1 - smoothstep(.18f,.46f,footprint);
    float pores = portrait_noise(x.xy*3.3f + x.z*.83f);
    float spots = portrait_noise(x.xy*.67f + x.z*.26f);
    float broad = portrait_noise(x.xy*.17f + x.z*.14f);
    float mottling = (broad-.5f)*.08f + (spots-.5f)*.13f + (pores-.5f)*.15f*detail;
    float3 tone = texel.rgb * (1.f + mottling * float3(.77f,1,1.15f));
    float rough = clamp(texel.a - .057f, .44f, .81f);
    float oil = .035f, ao = 1, fold = 0, medial = 0;
    float lips = 0, lipRelief = 0;
    if (fit.aperture.w == 1) {
        float front = smoothstep(-18.f, 7.f, p.z);
        float orbital = soften(length(q / float2(17,11))) * front;
        float cheek = soften(length((q - float2(5,-26)) / float2(21,14))) * front;
        float bridge = soften(x.x / 13.f)*soften((x.y+14.f)/39.f)*front;
        float forehead = soften(length((x.xy-float2(0,36))/float2(30,20))) * front;
        float shine = saturate(.54f*bridge + .5f*forehead + .29f*cheek);
        float redness = cheek + bridge*.36f;
        tone *= 1 + float3(.12f,-.105f,-.045f) * redness;
        tone *= 1 + float3(-.09f,-.19f,-.14f) * orbital;
        rough -= .072f * shine;
        oil += shine * .070f;
        float fleck = smoothstep(.824f,.963f,spots) * (.5f+.5f*broad);
        tone *= 1 - fleck*float3(.21f,.31f,.36f)*saturate(cheek+bridge+forehead);

        // Fade into the inner socket and nasal vestibule, including indirect
        // light. A bright grazing lobe in either cavity reads as a hole.
        float u = q.x / (fit.aperture.x*scale);
        medial = soften((u+.95f)/.235f)*soften((q.y+2.6f)/4.2f)*smoothstep(-4.f,6.f,p.z);
        float shape = saturate(1.f-u*u);
        float canthus = (-1.2f + u*.6f) * (1.f-shape);
        float top = fit.aperture.y*scale*shape + canthus;
        float bottom = -fit.aperture.z*scale*shape + canthus;
        float lateral = 1 - smoothstep(.82f,1.14f,abs(u));
        float upper = soften((q.y-top-.25f)/.82f) * lateral * front;
        float lower = soften((q.y-bottom+.10f)/.57f) * lateral * front;
        float crease = soften((q.y-top-3.25f+.38f*u)/.65f) * lateral * front;
        float socket = (1-smoothstep(6.8f,12.9f,p.z)) * soften(q.y/7.f) * lateral;
        float nose = soften((abs(x.x)-8.f)/4.25f)*soften((x.y+35.7f)/2.5f) * front;
        nose = max(nose, soften((abs(x.x)-7.6f)/4.5f)*soften((x.y+34.8f)/4.1f)*front*(1-smoothstep(30.f,39.f,x.z)));
        ao *= 1 - .31f*orbital;
        ao *= 1 - .83f*socket*front;
        ao *= 1 - .74f*nose;
        ao *= 1 - .32f*crease;
        ao *= 1 - .84f*upper;
        tone *= 1 - float3(.13f,.43f,.39f)*lower;
        oil += lower*.34f;
        rough -= .095f*lower;

        // Tapered brow bed behind the independently posed fibers.
        float t = saturate((side*x.x-6.f)/48.f);
        float bow = 17.9f + 4.9f*sin(t*3.75f) - 1.4f*t*t;
        float depth = q.y-bow;
        float strand = mix(side*x.x - q.y*.48f, -depth, smoothstep(.12f,.63f,t));
        float grain = portrait_noise(float2(strand*2.8f,side*x.x*.24f));
        float band = soften((depth+.71f*(grain-.5f)) / (3.74f-2.21f*t));
        float brow = band*smoothstep(0.f,.088f,t)*(1-smoothstep(.82f,1.f,t))*front;
        ao *= 1 - (.57f+.23f*grain)*brow;

        float3 lip = (point-fit.mouth.xyz)*scale;
        float a = lip.x / (fit.mouth.w*scale);
        float y = lip.y + 1.5f*a*a;
        float width = saturate(1 - a*a);
        float peak = soften((abs(a)-.246f)/.158f);
        float height = y > 0 ? 6.65f + 1.98f*peak : 8.27f - .55f*a*a;
        float bend = portrait_noise(float2(lip.x*.36f,lip.y*.31f))-.5f;
        float flow = lip.x*(1.f + .018f*lip.y) + .13f*sin(lip.y*.62f)+.54f*bend;
        float ridge = portrait_noise(float2(flow*1.48f,lip.y*.26f));
        float grooves = portrait_noise(float2(3.65f*flow+.42f*ridge,lip.y*.68f));
        float contour = abs(y) - height*width + .48f*(ridge-.5f)*detail;
        lips = (1-smoothstep(-.93f,1.22f,contour)) * (1-smoothstep(.84f,1.08f,abs(a))) * front;
        float furrow = (.19f*(ridge-.5f)+.16f*(grooves-.5f))*detail;
        float vermilion = smoothstep(-2.5f,1.4f,y);
        float3 hue = mix(float3(1.14f,.805f,.92f),float3(.978f,.69f,.82f),vermilion);
        tone *= mix(float3(1),hue*(1.f+furrow),lips);
        // The paired ridges end at the peaks of the upper lip. Fade
        // them toward the nose and at the outer taper of the border.
        float channel = soften((y-12.3f)/5.4f)*smoothstep(6.f,10.f,y)*front;
        rough += .042f*channel + .021f*bridge;
        oil *= 1.f - .27f*channel;
        float column = soften((abs(a)-.224f+.008f*(y-11.f))/.083f);
        float groove = channel*(soften(a/.176f)-.51f*column);
        float rim = soften((contour-.57f)/.65f)*soften(a/.56f)*vermilion*front;
        tone *= 1.f-.078f*groove+.055f*rim;
        lipRelief = .13f*groove-.042f*rim-.079f*lips*furrow;
        float cavity = (1-smoothstep(-1.65f,2.8f,lip.z + a*a*12.8f)) * soften(y/7.f);
        float part = soften(y/.84f) * (1-smoothstep(.8f,1.09f,abs(a)));
        float inside = (1-smoothstep(-.8f,.25f,lip.z + a*a*12.f))*(1-smoothstep(4.f,10.f,abs(y)));
        ao *= 1 - .89f * max(cavity,inside)*(1-smoothstep(.78f,1.15f,abs(a))) * smoothstep(-45.f,-23.f,p.z);
        ao *= 1 - .58f*part*front;
        rough = mix(rough, .463f + .034f*vermilion - .41f*furrow, lips);
        oil += .068f*lips*(1.f-.52f*vermilion);
        float corner = soften((abs(a)-1.f)/.175f)*soften((y+.9f)/2.3f);
        ao *= 1 - .46f*corner*front;

        // Expression creases follow bind coordinates through jaw and lid
        // motion. Fade unresolved folds before their orientation aliases.
        float smile = fit.expression.y, browLift = fit.expression.x;
        float laugh = soften((abs(x.x)-15.f+.46f*(x.y+43.f)) / 2.9f)*soften((x.y+55.f)/13.f);
        float crows = soften((q.x-17.f)/5.f)*soften(q.y/6.f);
        float arc = x.y-38.8f + .0042f*x.x*x.x;
        float drift = portrait_noise(x.xy*float2(.138f,.072f));
        float lift = arc + .71f*sin(x.x*.28f) + .48f*(drift-.5f) + .23f*(spots-.5f)*detail;
        float lines = soften(lift/(.47f+.35f*drift))*(.42f+.51f*drift)
                    + .40f*soften((arc-6.5f+.6f*cos(x.x*.2f))/.52f)*soften((x.x+7.f)/18.f);
        float fan = q.y*(.85f-.019f*(q.x-17.f))-.17f*q.x+.72f*(drift-.5f);
        float strain = soften((abs(x.x)-3.6f+.17f*(x.y-23.f)+.46f*drift)/1.f);
        fold = smoothstep(.03f,1.f,smile) * (.16f*laugh + .15f*crows*pow(abs(sin(fan)),6.f))
             + max(0.f,browLift)*.225f*lines*forehead
             + max(0.f,-browLift)*.155f*strain*soften((x.y-22.f)/7.f);
        fold *= front;
        // The chart and the analytic fallback can cover the same furrow.
        // Keep the stronger occlusion and relief, never two stacked folds.
        ao *= 1 - max(fold, .30f*depthMask) * (1-smoothstep(.6f,1.25f,footprint));
        fold = max(fold, 5.f*depthMask);
    }
    return {tone,clamp(rough,.32f,.84f),saturate(ao),saturate(oil),fold,medial,lips,lipRelief};
}

// A fitted character owns water retention. Finish the full layered
// response before applying scene extinction, including at the hairline.
static float4 portrait_finish(float3 light, Varying p, constant Camera &camera,
                              constant float4 *environment) {
    float3 result = snapshot_haze(light,distance(p.world,camera.eye.xyz),environment);
    return float4(min(result,float3(65504.f)),1);
}

// Single-scatter return of material_direct under unit uniform radiance,
// for the fitted dielectric (F0 = .04). Two quadratics fit the integral
// over N.V = 0...1 and perceptual roughness from .275 to .91. Both layers
// use the same fit. The sky gradient still uses the scene's direction filter.
static float2 skin_sky_return(float2 nv, float2 roughness) {
    float2 x = saturate(abs(nv));
    float2 r = clamp(roughness,.275f,.91f) - .275f;
    float2 p = .430469f + r*(.355126f - .348594f*r)
             + x*(-.937962f - .012942f*r + .784902f*x);
    float2 q = 1.f + r*(4.087769f + 15.079311f*r)
             + x*(-1.533065f + .334761f*r + 7.880908f*x);
    return saturate(p/q);
}

// At a curved lip or eyelid the smooth normal can cross the view
// tangent inside a front-facing triangle. Reflect only its view component.
// Flipping the whole normal swaps the sky and ground and can turn a dark
// underside toward the key. Keep a positive cosine at the exact tangent.
static float3 skin_lobe_normal(float3 n, float3 view) {
    float facing = dot(n,view);
    return n + view*(max(abs(facing),.0001f) - facing);
}

// Filter the two chart directions independently of procedural bends.
// Taking derivatives of already filtered noise is undefined at a seam.
static float groom_noise(float2 flow, float2 span, float2 frequency) {
    float size = length(span*frequency);
    return mix(portrait_noise(flow*frequency),.5f,smoothstep(.27f,.96f,size));
}

struct RootBand { float density, variation; };

static RootBand root_strokes(float lateral, float distanceMM, float mm) {
    float side = lateral*rsqrt(42.f+lateral*lateral);
    float s = lateral - side*distanceMM*(.82f+.027f*distanceMM);
    float2 flow = float2(s,distanceMM);
    float2 span = float2(mm);
    float wave = groom_noise(flow,span,float2(.14f,.082f));
    flow.x += 1.52f*(wave-.5f);
    float bunch = groom_noise(flow,span,float2(.58f,.14f));
    flow.x += .42f*bunch;
    float wisps = groom_noise(flow,span,float2(2.1f,.23f));
    float hairs = groom_noise(flow,span,float2(6.7f,.31f));
    float depth = distanceMM+2.7f*(wave-.5f)+1.45f*(bunch-.5f);
    float bed = smoothstep(-8.3f,-.72f,depth);
    float tips = smoothstep(-10.5f,-2.8f,depth);
    float density = saturate(.40f*bunch + .79f*wisps + .85f*hairs-.57f);
    return {bed+(1.f-bed)*tips*density,.36f*wave+.20f*bunch+.28f*wisps+.16f*hairs};
}

static RootBand portrait_roots(float3 rest, float distanceMM, float mm, constant PortraitFit &fit) {
    // A clamped frontal projection collapses the comb behind the temples.
    // Use overlapping angular charts, each away from its own branch cut.
    float3 offset = rest - 500.f*(fit.left.xyz+fit.right.xyz);
    float radius = 1350.f*(fit.right.x-fit.left.x);
    float z = radius+offset.z;
    float r = length(float2(offset.x,z));
    // At the pole the angle has no preferred direction. Filter to the
    // mean density before the angular frequency becomes unresolvable.
    if (r < 1.f) return root_strokes(0,distanceMM,12.f);
    // All four bands are fully filtered at 6.4 mm. Reach that
    // limit continuously, even at extreme magnification.
    float floorMM = 6.4f*(1.f-smoothstep(1.f,3.f,r));
    float span = max(floorMM,mm*max(1.f,radius/r));
    if (z >= 0) return root_strokes(radius*atan2(offset.x,z),distanceMM,span);
    float f = smoothstep(.48f,.87f,-z/r);
    float back = radius*atan2(-offset.x,-z);
    if (f >= 1) return root_strokes(back,distanceMM,span);
    RootBand a = root_strokes(radius*atan2(offset.x,z),distanceMM,span);
    if (f <= 0) return a;
    RootBand b = root_strokes(back,distanceMM,span);
    return {mix(a.density,b.density,f),mix(a.variation,b.variation,f)};
}

static float4 fitted_skin(SkinSurface surface, constant Camera &camera, constant float4 *environment,
                          constant float4 *profile, constant PortraitFit &fit,
                          texture2d<float> map, texture2d<float> pigment, texture2d<float> detail,
                          texture2d<float> masks, sampler s, float visibility, float oppositeVisibility) {
    Varying p = surface.center();
    float4 g = surface.gradients();
    float3 dx = dfdx(p.world), dy = dfdy(p.world);
    float2 size = float2(length(dx),length(dy));
    // The texture filter and scatter use world space. Frequencies painted
    // on the neutral mesh must instead follow its projected footprint.
    float span = max(length(dfdx(p.tangent.xyz)),length(dfdy(p.tangent.xyz)));
    float mm = span*1000.f;
    float3 posedNormal = environment_normal(p.normal);
    float3 n = posedNormal;
    float4 data = sample_mapped(map,s,p.uv,&g);
    // Match shade_material_normal at the view tangent. With local lamps
    // subtracting two interpolated world positions can reverse the sign.
    float3 toEye = environment && environment[0].x > 0 ? -p.eyeRelative : camera.eye.xyz - p.world;
    float3 v = toEye * rsqrt(max(dot(toEye, toEye), 1e-8f));
    if (fit.aperture.w == 9) {
        bool upper = p.uv.y < .5f;
        float3 eye = portrait_side(p.tangent.xyz,fit);
        float closure = eye.x == fit.left.x ? fit.eyes.x : fit.eyes.y;
        float ends = 1-smoothstep(.37f,.50f,abs(p.uv.x-.5f));
        float duct = soften((p.uv.x-.072f)/.081f);
        float2 band = float2(p.uv.x,upper ? .25f : .75f);
        float3 rim = map.sample(s,band,level(0.f)).rgb;
        float wet = (1-closure)*max(ends,duct)*(.12f+.88f*portrait_noise(float2(p.uv.x*72.f,eye.x*1000.f)));
        float4 film = shade_material_normal(p,camera,float2(0,upper ? .67f : .51f-.19f*wet),
            rim*float3(.96f,.82f,.82f),n,visibility,float3(0),float3(0),false,environment,float3(0),
            float2(upper ? .015f : .42f*wet,.24f),profile,1.f,false);
        float gain = upper ? .15f : .30f+.22f*wet+.095f*duct;
        return portrait_finish(film.rgb*gain*(.68f+.32f*ends),p,camera,environment);
    }
    if (fit.aperture.w == 6 || fit.aperture.w == 7 || fit.aperture.w == 10) {
        float band = min(3.f,floor(p.uv.y*4));
        float2 palette = float2(p.uv.x, (band+.5f)*.25f);
        float3 color = map.sample(s, palette, level(0.f)).rgb;
        float3 m = (p.tangent.xyz-fit.mouth.xyz) / fit.mouth.w;
        float edge = abs(m.x);
        float cavity = (1-smoothstep(.41f,1.f,edge)) * smoothstep(.01f,.42f,fit.expression.z);
        // Each band reserves an inset for filtering. Measure from the
        // biting edge toward the gum on either arch. Keep fine structure
        // in bind space and remove it at subpixel coverage.
        float h = saturate((fract(p.uv.y*4.f)-.08f)/.84f);
        float x = abs(2*p.uv.x-1);
        float fine = 1-smoothstep(.09f,.29f,mm);
        float wet = .01f;
        float shade = .10f;
        float rough = .64f;
        float exposed = band == 0 ? 0.f : 1.f;
        if (band == 2) {
            bool upper = fit.aperture.w == 6;
            float root = upper ? h : 1-h;
            float bevel = pow(x,4.f);
            float enamel = fine * (portrait_noise(float2(147.f*m.x,4.f*root))-.5f);
            // Irregular dentin lobes show through the incisal edge.
            // Suppress the fine relief before a ridge reaches one pixel.
            float lobes = (1-smoothstep(.30f,.95f,mm))*(portrait_noise(float2(13.f*m.x,1.7f*root))-.5f);
            float tips = 1-smoothstep(.025f,.33f,root+.065f*lobes+.034f*enamel);
            // Warm dentin shows through a thinner, cooler edge. Fine
            // enamel ridges follow the neutral chart as the head turns.
            float ridges = fine*(portrait_noise(float2(37.f*m.x,2.f*root))-.5f);
            float ivory = smoothstep(.14f,.68f,edge);
            color *= mix(float3(1.f,.95f,.87f),float3(.63f,.74f,.82f),tips);
            color *= mix(float3(1),float3(.96f,.90f,.81f),ivory);
            color *= mix(float3(1.f),float3(.85f,.69f,.55f),smoothstep(.29f,1.f,root));
            float shoulder = smoothstep(.30f,.91f,x);
            color *= (1.f+.046f*enamel+.072f*ridges+.087f*lobes)*(1.f-.13f*shoulder-.12f*bevel);
            float arc = 1-smoothstep(.13f,.8f,root);
            float recess = smoothstep(.48f,.92f,edge);
            float shadow = 1.f-recess*(upper ? .64f : .97f);
            shade = (.098f + cavity * (.14f + .58f*arc)) * (upper ? 1.f : .53f) * shadow;
            rough = .39f+.05f*enamel+.05f*bevel;
            wet = .14f * (1-bevel);
        } else if (band == 3) {
            // The tongue recedes into the unlit posterior cavity. Avoid
            // a bright cut line along the rear and side boundaries.
            float tip = (1-smoothstep(.52f,.97f,h))*(1-smoothstep(.65f,1.f,x));
            float papilla = fine * (portrait_noise(m.xy*77.f)-.5f);
            color *= float3(.91f,.73f,.71f)*(1.f+.31f*papilla);
            color *= 1-.24f*soften(25.f*m.x);
            color = mix(map.sample(s,float2(p.uv.x,.125f),level(0.f)).rgb,color,tip);
            exposed = tip;
            shade += .48f*tip*cavity;
            rough -= .2f*tip;
            wet += .18f*tip;
        } else if (band == 1) {
            shade = .14f+.14f*cavity;
            wet = .11f;
            rough = .5f;
        }
        // Keep the underside of a rolled crown in shadow as a smooth
        // normal on the oral surface passes the view tangent.
        n = skin_lobe_normal(n,v);
        p.normal = n;
        float2 sky = skin_sky_return(float2(dot(n,v)),float2(rough,.29f));
        float4 lit = shade_material_normal(p,camera,float2(0,rough),color,n,visibility,
            float3(0),float3(0),false,environment,float3(0),float2(wet,.29f),profile,1.f,false,nullptr,sky);
        // The occluded rear only receives a diffuse return. Suppress
        // the grazing Fresnel lobe at its junction with the tongue.
        float3 bounce = min(lit.rgb, p.color.rgb*color*.72f);
        return portrait_finish(mix(bounce,lit.rgb,exposed)*shade,p,camera,environment);
    }
    float through = 0;
    if (fit.response.w > .5f && fit.aperture.w == 1) {
        float4 base = sample_mapped(pigment,s,p.uv,&g);
        base.rgb = saturate(base.rgb / max(base.a,.001f));
        float4 d = sample_mapped(detail,s,p.uv,&g);
        float3 filtered = portrait_scatter(pigment,s,p.uv,g,base.rgb,size);
        float coverage = smoothstep(.6f,.98f,base.a);
        data = mix(data, float4(filtered,d.a),coverage);
        n = portrait_relief(n,dx,dy,g,(d.xyz*2-1)*coverage);
        if (fit.response.w > 1.5f) through = d.b * coverage;
    }
    float crease = 0;
    if (any(fit.creases > 0.f)) {
        // One filtered sample per active face fragment, including the
        // fourth linear channel. No color conversion or alpha coverage.
        crease = saturate(dot(sample_mapped(masks,s,p.uv,&g),fit.creases));
    }
    float faceSpan = span*64.f/(fit.right.x-fit.left.x);
    PortraitSkin region = portrait_regions(p.tangent.xyz,data,faceSpan,fit,crease);
    // A physical pore field and shallow creases in a stable rest frame.
    float3 rest = p.tangent.xyz*1000.f;
    float2 plane = rest.xy + rest.z * float2(.22f,.31f);
    float amount = (1-smoothstep(.046f,.145f,mm)) * (1-.96f*region.lips);
    float3 grain = portrait_grain(rest,p.grainXZ);
    float pit = grain.x * amount;
    region.roughness += .032f*grain.z*amount;
    region.color *= 1.f+.133f*grain.z*amount;
    // Retain exposure across cuts. Water forms beads, sweat collects on
    // the T-zone, and soil desaturates highlights under the same light.
    float rain = fit.surface.x;
    float film = saturate(rain + fit.surface.y * saturate(.18f+7.f*region.oil));
    float dirt = fit.surface.z * smoothstep(.44f,.90f,portrait_noise(plane*.109f));
    // Beads gather into sparse patches. A broad film softens the surface
    // without turning all wet skin into a mirror.
    float patches = smoothstep(.32f,.84f,portrait_noise(plane*.14f));
    float droplets = smoothstep(.72f,.97f,portrait_noise(plane*.92f))*patches*rain;
    float beadScale = 1-smoothstep(.18f,.62f,mm);
    float bead = droplets*beadScale;
    region.color = mix(region.color, float3(.085f,.051f,.026f),dirt*.69f);
    region.roughness = clamp(region.roughness+.14f*dirt-.072f*film-.11f*bead,.275f,.87f);
    region.oil = saturate(region.oil + .132f*film+.28f*bead);
    float bump = grain.y;
    float3 gx = cross(dy,n), gy = cross(n,dx);
    float det = dot(dx,gx);
    float3 slope = (gx*dfdx(bump) + gy*dfdy(bump))*(.001f*amount);
    slope += (gx*dfdx(region.lipRelief)+gy*dfdy(region.lipRelief))*(.001f*(1-smoothstep(.17f,.54f,faceSpan)));
    slope -= (gx*dfdx(droplets) + gy*dfdy(droplets))*(.00003f*beadScale);
    slope += (gx*dfdx(region.fold)+gy*dfdy(region.fold)) * (.000018f*(1-smoothstep(.6f,1.25f,faceSpan)));
    slope *= sign(det)/max(abs(det),1e-10f);
    n = normalize(n + clamp(slope,-.17f,.17f)*smoothstep(.2f,.65f,dot(n,v)));
    float3 color = region.color*(1.f - .114f*pit - .038f*film);
    float unblocked;
    float2 rough = float2(region.roughness + .036f*pit, .36f-.073f*film);
    float3 shading = skin_lobe_normal(n,v);
    p.normal = skin_lobe_normal(posedNormal,v);
    float2 facing = float2(dot(shading,v),dot(p.normal,v));
    float4 lit = shade_material_normal(p,camera,float2(0,rough.x),
        color,shading,visibility,float3(0),float3(0),false,environment,float3(0),
        float2(region.oil,rough.y),profile,1.f,false,&unblocked,skin_sky_return(facing,rough),
        1.f-saturate(abs(p.material)),float4(posedNormal,saturate(-p.material)));
    if (through > 0) {
        // Beer attenuation at three approximate diffusion lengths. Only
        // back illumination enters this lobe. No extra light in darkness.
        float3 incoming = directionalLightDirection(camera,float3(0,0,1));
        float3 radiance = directionalLightRadiance(camera,float3(0));
        float3 transmittance = pow(float3(through), float3(1,2.18f,4.36f));
        float wrap = saturate(-dot(n,incoming)) * (.49f+.51f*saturate(dot(-incoming,v)));
        lit.rgb += p.color.rgb * color * transmittance * radiance * (wrap * oppositeVisibility * unblocked * .22f);
    }
    if (fit.aperture.w == 1 && fit.roots.w > 0) {
        // At a grazing temple, adjacent pixels can land on separate
        // layers. Fade the fine bands before that silhouette.
        float grazing = 1.f - smoothstep(.08f,.43f,facing.y);
        RootBand band = portrait_roots(rest,p.tangent.w*1000.f,max(mm,1.85f*grazing),fit);
        float3 pass = fit.roots.xyz;
        pass += pass*(1.f-pass)*(.33f-.66f*band.variation);
        lit.rgb *= mix(float3(1),pass,band.density);
    } else if (fit.aperture.w == 1) {
        // Sub-millimetre edge wisps between the supplied roots. Match their
        // colour to the absorbing underlayer and retain the scalp silhouette.
        float root = p.tangent.w*1000.f;
        float stroke = rest.x - sign(rest.x-fit.mouth.x*1000.f)*(.62f*root+.019f*root*root);
        float tufts = portrait_noise(float2(.54f*stroke,.14f*root));
        float fine = portrait_noise(float2(4.4f*stroke,.36f*root));
        float density = smoothstep(-8.f,.4f,root+2.8f*tufts+1.8f*fine-2.f);
        float hair = saturate(density*(.54f+.55f*tufts+.25f*fine));
        region.occlusion *= 1 - .80f*hair;
    }
    if (fit.aperture.w == 1) {
        float3 seam = (p.tangent.xyz-fit.mouth.xyz)*1000.f;
        float forward = max(0.f,dot(n,v));
        float3 along = seam/(fit.mouth.w*1000.f);
        float radius = abs(along.x);
        float arch = -along.z-.53f*radius*radius;
        float corner = 1-smoothstep(1.08f,1.76f,radius);
        float inside = smoothstep(.015f,.20f,arch)*(1-smoothstep(.51f,.92f,abs(along.y)))
                     * (1-smoothstep(1.3f,1.72f,radius))*smoothstep(-2.8f,-2.1f,along.z);
        float oral = soften((seam.y+1.1f)/5.f)*corner;
        float nasal = soften((seam.y-29.f)/5.f)*soften((abs(seam.x)-7.f)/6.f);
        float rim = (1-smoothstep(.02f,.51f,forward))*saturate(oral+nasal)
                  * smoothstep(-38.f,-24.f,seam.z);
        // The inner folds of the eyelids also catch grazing rays. Limit
        // their cool grazing lobe in the same rest frame as the lid masks.
        float fold = saturate(1.54f*region.medial)*(1-smoothstep(.21f,.65f,forward));
        lit.rgb = mix(lit.rgb,min(lit.rgb,region.color*float3(.48f,.27f,.27f)),fold);
        region.occlusion *= 1-.39f*fold;
        // Inside the wet lip the illuminant is mostly a diffuse return.
        // Bound grazing energy by the local pigment. Fade back onto the
        // cheek instead of drawing a black line at the aperture.
        float3 diffused = min(lit.rgb,region.color*float3(.74f,.42f,.45f));
        lit.rgb = mix(lit.rgb,diffused,max(inside,rim));
        float recess = smoothstep(.17f,1.05f,-along.z);
        region.occlusion = mix(region.occlusion*(1-.6f*rim),mix(.15f,.016f,recess),inside);
    }
    return portrait_finish(lit.rgb*region.occlusion,p,camera,environment);
}

// A matte-to-oily roughness field in alpha. Its fine-scale variation also
// perturbs the normal. Use the primitive's own UV derivatives at silhouettes.
// Chart-based skin carries an immutable bind-space centimetre frame. Work
// there rather than screen coordinates so freckles, fine lines and pores
// follow their own surface through expressions, head turns and movement.
static float chart_band(float p, float width) {
    float t = saturate(1.f - p*p/(width*width));
    return t*t;
}

// The lip seam straddles the face and body charts. Compute its
// occlusion in the common rest frame, including the cavity side of
// the split. The envelope is independent of camera and tessellation.
static float chart_recess(float3 bind, constant PortraitFit &fit) {
    float3 q = (bind - fit.chartOrigin.xyz) / float3(fit.chartOrigin.w,fit.proportions.xy);
    float x = abs(q.x);
    float mouth = abs(q.y+6.74f);
    // The three fits use the same normalized muzzle. A soft envelope
    // avoids faceted shadow edges on the short underside of the nose.
    float lip = (1-smoothstep(.14f,.51f,mouth))*(1-smoothstep(2.44f,3.38f,x));
    float ala = q.y+4.17f-.12f*x*x;
    float nostril = (1-smoothstep(.19f,.79f,abs(ala)))*(1-smoothstep(1.43f,2.11f,x));
    float recess = max(lip,.77f*nostril*(1-smoothstep(2.73f,4.51f,q.z)));
    return recess*smoothstep(-.84f,1.03f,q.z)*fit.groom.w;
}

static float2 chart_skin(thread float4 &sample, float3 bind, constant PortraitFit &fit,
                         thread float &sky) {
    float3 q = (bind - fit.chartOrigin.xyz) / float3(fit.chartOrigin.w,fit.proportions.xy);
    float footprint = max(length(dfdx(q)),length(dfdy(q)));
    float x = abs(q.x), y = q.y;
    if (fit.groom.x > 0 && y > -5.f) {
        // Soft follicle coverage and contact follow the new cut in bind
        // space. The old cook can also contain a fixed, baked fringe.
        float3 r = q-float3(0,1,-7);
        float angle = atan2(r.x,r.z+1e-5f);
        float f = abs(angle);
        // The lining and leading locks use CharacterHaircut.border.
        float peak = .039f*cos(5*angle+.3f*fit.groom.z) + .017f*sin(11*angle);
        float wisps = .013f*sin(23*angle+fit.groom.z)+.006f*cos(37*angle+fit.groom.y);
        float fringe = fit.groom.x+.086f*fit.groom.y+peak+wisps+.027f*sin(3*angle+fit.groom.z);
        float hairline = mix(fringe,1.54f,smoothstep(.57f,1.23f,f)) + .55f*smoothstep(1.74f,2.27f,f);
        hairline += .137f*exp(-powr(abs(f-1.30f)/.12f,2.f)) - .078f*exp(-powr(abs(f-1.60f)/.14f,2.f));
        float band = hairline - atan2(length(r.xz),r.y);
        float comb = angle - band*(.24f*sin(3.f*angle)+.24f*fit.groom.z);
        float roots = portrait_noise(float2(comb*33.f,band*14.f));
        float shade = smoothstep(-.057f,.083f,band + .031f*(roots-.5f));
        float direction = comb*361.f+band*17.f*sin(3.f*angle+1.1f);
        float grain = (portrait_noise(float2(direction,band*10.f))-.5f)
                     * (1-smoothstep(.012f,.062f,footprint));
        float down = smoothstep(-.117f,-.01f,band + grain*.09f)*(1-smoothstep(-.005f,.078f,band));
        shade = saturate(shade + .15f*down*(.5f+grain));
        // Root coverage blocks the sky as well as darkening the skin.
        // Without this term the grazing skin lobe draws a bright stripe
        // under the leading hairs, especially with a high curly cut.
        sky = 1.f - .965f*shade;
        sample.rgb *= 1.f - float3(.65f,.69f,.71f)*shade;
        sample.rgb *= 1.f + grain * 1.14f * shade;
    }
    if (fit.browDensity > 0) {
        // Very short roots and their contact shadow between the longer
        // hairs. Use the source attachment coordinates. The skin and the
        // brow travel together through an arch edit or an expression.
        float3 rel = bind - fit.chartOrigin.xyz;
        float u = (abs(rel.x)-1.35f)/4.37f;
        float t = saturate(u);
        float line = 1.02f+.53f*sin(2.65f*t)-.25f*t*t*t;
        float s = rel.y-line;
        float inside = smoothstep(-.02f,.13f,u)*(1-smoothstep(.79f,1.f,u));
        inside *= smoothstep(-2.7f,-.55f,rel.z);
        float offset = t*139.f - s*(4.7f + t*33.f);
        float bush = portrait_noise(float2(offset*.24f,rel.y*4.f));
        float strand = portrait_noise(float2(offset,s*5.f));
        float variation = (strand-.5f)*(1-smoothstep(.008f,.058f,footprint));
        float density = chart_band(s+.044f*(bush-.5f),.42f-.22f*t);
        density *= inside * (.68f + .58f*bush + .59f*variation);
        sample.rgb *= 1 - float3(.73f,.83f,.86f)*saturate(fit.browDensity*density);
    }
    if (fit.groom.w == 0) return 0;
    float4 initial = sample;
    float front = smoothstep(-1.9f,1.1f,q.z);
    float age = fit.proportions.z;
    float exposure = fit.proportions.w;
    float freckles = saturate(.21f+.69f*fit.detail.x);
    float seed = fit.detail.y*17.f;
    float crease = saturate(.017f + age*(.94f+.33f*fit.detail.z) + .09f*fit.detail.z + .075f*exposure);
    float2 local = q.xy + float2(.11f*q.z,seed);
    float region = chart_band(x-3.8f,3.4f)*chart_band(y+3.f,2.4f);
    float cheek = front*region;
    float mask = front * max(region,.63f*chart_band(y+2.8f,1.55f)*chart_band(x,3.1f));
    float patch = portrait_noise(local*float2(1.8f,1.37f));
    float skin = portrait_noise(local*.68f);
    float2 cells = local*float2(6.7f,7.4f) + .33f*patch;
    float2 key = floor(cells);
    float chance = portrait_hash(key+float2(31.6f,13.7f));
    float2 centre = .22f + .56f*float2(portrait_hash(key),portrait_hash(key.yx+.91f));
    float dotSize = .10f+.15f*portrait_hash(key+.17f);
    float coverage = 1-smoothstep(.025f,.17f,footprint);
    float spot = 1-smoothstep(dotSize*.3f,dotSize+min(.26f,footprint*4.f),length(fract(cells)-centre));
    spot *= coverage*smoothstep(.9f-.27f*freckles,1.f,chance)*mask*freckles;
    float tone = (patch-.5f)*coverage + .6f*(skin-.5f);
    sample.rgb *= 1.f + tone*float3(.085f,.115f,.096f)*front;
    sample.rgb *= 1.f - float3(.37f,.58f,.64f)*spot;
    sample.rgb *= 1.f + float3(.045f,-.053f,-.08f)*exposure*cheek;
    // Keep a coherent pair of upper and lower planes beneath each orbit.
    float under = y+1.55f-.13f*(x-3.1f)*(x-3.1f);
    float orbit = chart_band(x-3.1f,2.42f);
    float fold = chart_band(under,.35f)*orbit;
    float line = x-(1.82f-.31f*(y+4.4f)-.035f*(y+5.f)*(y+5.f));
    float smile = chart_band(line,.32f)*chart_band(y+5.7f,2.27f);
    // Keep the geometry of each crease independent of the pixel
    // footprint. Only its contrast falls away at distance.
    float wave = .08f*sin(q.x*1.5f+seed)+.18f*cos(x*.96f)+.095f*(skin-.5f);
    float brow = max(chart_band(y-3.08f+wave,.062f),.71f*chart_band(y-3.89f+wave*.68f,.065f));
    brow *= chart_band(x,5.9f);
    float side = x-4.85f;
    float outer = y+.20f+.05f*(skin-.5f);
    float corner = chart_band(side-.74f,1.1f)*max(chart_band(outer+side*.37f,.078f),
                         .80f*chart_band(outer+side*.075f+.20f,.069f));
    float bag = chart_band(under-.31f,.46f)*orbit;
    float lipEdge = chart_band(y+6.63f,1.21f)*chart_band(x,2.48f);
    float jaw = chart_band(x-(2.4f-.29f*(y+6.8f)),.25f)*chart_band(y+7.93f,1.54f);
    float glabella = chart_band(x-.39f+.064f*wave,.115f)*chart_band(y-2.04f,1.44f);
    float finer = chart_band(under+.48f+.067f*(patch-.5f),.083f)*orbit;
    float broken = .65f+.5f*portrait_noise(local*2.9f);
    float broad = .91f*fold+.93f*smile+.62f*jaw-.39f*bag;
    float fine = (.87f*brow+.96f*corner+.65f*finer+.64f*glabella)*broken;
    float2 height = crease*front*float2(broad,fine);
    float2 weights = float2(1.f,coverage);
    float furrow = dot(height,weights);
    sample.rgb *= 1.f-furrow*float3(.33f,.40f,.44f);
    float worn = age*front*max(.57f,1.f+exposure*.54f);
    float blotch = smoothstep(.56f,.86f,portrait_noise(local*3.52f)) * (.46f+.54f*skin);
    float surround = saturate(orbit*chart_band(y-.04f,1.83f));
    float patina = worn*(.24f*blotch*coverage + .12f*surround + .062f - .12f*tone);
    sample.rgb *= 1.f - patina*float3(.62f,.84f,.88f);
    sample.rgb *= 1.f + worn*lipEdge*float3(-.15f,.07f,.08f);
    sample.a = saturate(sample.a+.055f*age+.037f*exposure*cheek+.118f*furrow);
    sample = mix(initial,sample,fit.groom.w);
    return fit.groom.w*float2(dot(dfdx(height),weights),dot(dfdy(height),weights));
}

// The fitted body chart also contains the inside of both eye sockets.
// Estimate the sky cut off by the rim in the same neutral centimetres
// as the lip seam. Keep the adjacent lid and globe charts independent.
static float chart_socket(float3 q) {
    float extent = max(abs(abs(q.x)-3.02f),abs(q.y));
    float wall = 1.f-smoothstep(1.57f,1.90f,extent);
    float depth = smoothstep(-2.1f,-1.64f,q.z)*(1.f-smoothstep(.72f,1.64f,q.z));
    return wall*depth;
}

// Submental shadow, two horizontal folds and paired neck bands fade to
// the unmodified body atlas below the collar and around the back.
static float2 chart_neck(thread float4 &sample, float3 bind, constant PortraitFit &fit) {
    float3 q = (bind - fit.chartOrigin.xyz) / float3(fit.chartOrigin.w,fit.proportions.xy);
    float x = abs(q.x);
    float throat = chart_band(x,6.6f)*chart_band(q.y+14.5f,6.2f)*chart_band(q.z+4.2f,7.4f);
    float patch = portrait_noise(q.xy*1.24f+float2(q.z*.32f,fit.detail.y*8.f));
    float y = q.y - x*x*.048f + .13f*(patch-.5f);
    float bands = chart_band(x-1.35f+(q.y+12.7f)*.27f,.63f);
    float folds = chart_band(y+14.49f,.16f) + .72f*chart_band(y+16.34f,.13f);
    float worn = fit.groom.w*fit.proportions.z*throat;
    float2 h = float2(.46f*bands,.83f*folds)*worn;
    float footprint = max(length(dfdx(q)),length(dfdy(q)));
    float2 response = float2(1.f,1.f-smoothstep(.07f,.21f,footprint));
    float shadow = dot(h,response)+worn*(.39f+.39f*(patch-.5f));
    sample.rgb *= 1.f - float3(.24f,.30f,.33f)*shadow;
    sample.a = saturate(sample.a+.055f*shadow);
    return float2(dot(dfdx(h),response),dot(dfdy(h),response));
}

static float4 skin_response(SkinSurface surface, constant Camera &camera, constant float4 *environment,
                            constant float4 *profile, texture2d<float> map, sampler s, float visibility, constant PortraitFit &fit) {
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
    float sky = 1.f, overhang = 0;
    if (fit.chart == 1 || fit.chart == 6) {
        float2 slope = fit.chart == 1 ? chart_skin(texel,p.tangent.xyz,fit,sky) : chart_neck(texel,p.tangent.xyz,fit);
        if (fit.groom.w > 0) overhang = chart_recess(p.tangent.xyz,fit);
        dx += .88f*slope.x;
        dy += .88f*slope.y;
    }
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
    float film = 0.f;
    if (fit.chart == 1 && fit.groom.w > 0) {
        // The wardrobe cook reserves this island for the actual moving
        // lower margin. Keep the wet return on that surface at a blink.
        float2 at = (p.uv*1024.f - float2(972,55))/float2(39,82);
        if (all(at >= 0) && all(at <= 1)) {
            float3 l = directionalLightDirection(camera,float3(0,0,1));
            float3 r = reflect(-v,n);
            float response = pow(saturate(dot(l,r)),14.f);
            float bead = .69f+.31f*portrait_noise(float2(at.x*37.f,1.7f));
            film = fit.groom.w * bead * (.15f+.85f*response) * visibility *
                   smoothstep(.09f,.30f,at.x)*(1-smoothstep(.72f,.984f,at.x));
        }
    }
    float3 rim = directionalLightRadiance(camera,float3(0)) * (.061f*film);
    float2 response = float2(-1.f);
    float rootLight = visibility * sky;
    float coat = sqrt(.29f*.29f+variance);
    if ((fit.chart == 1 || fit.chart == 6) && fit.groom.w > 0) {
        // Use the fitted skin integral on both charts. A smooth
        // mirror estimate at the grazing angle leaves a bright outline
        // even on a rough jaw. Keep the key separate from the sky.
        n = skin_lobe_normal(n,v);
        float cosine = saturate(dot(n,v));
        float grazing = .04f + .96f*pow(1.f-cosine,5.f);
        response = mix(float2(grazing),skin_sky_return(float2(cosine),float2(rough,coat)),fit.groom.w);
        response *= 1.f-.96f*overhang;
        sky *= 1.f-.62f*overhang;
        if (fit.chart == 6) {
            float3 q = (p.tangent.xyz-fit.chartOrigin.xyz)/float3(fit.chartOrigin.w,fit.proportions.xy);
            float cover = .92f*chart_socket(q);
            sky *= 1.f-fit.groom.w*cover;
            // Resolve the angular opening below the shadow map's bias.
            // A cone with cosine h excludes h squared of a diffuse hemisphere.
            // Use the posed normal before any view-dependent lobe fit.
            float3 key = directionalLightDirection(camera,float3(-.64f,.74f,.33f));
            float elevation = dot(environment_normal(p.normal),key);
            float h = sqrt(cover);
            float clear = smoothstep(h-.17f,h+.09f,elevation);
            rootLight *= 1.f-fit.groom.w*cover*(1.f-clear);
        }
    }
    return shade_material_normal(p, camera, float2(0, rough), texel.rgb, n, rootLight,
                                 float3(0), float3(0), false, environment, rim,
                                 float2(.075f*oil+.195f*film, coat), profile,
                                 1.f, true, nullptr, response, sky, float4(n,.70f*overhang));
}

fragment float4 portrait_skin(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float4 *profile [[buffer(9)]],
        constant PortraitFit &fit [[buffer(11)]],
        texture2d<float> pigment [[texture(4)]], texture2d<float> detail [[texture(5)]],
        texture2d<float> masks [[texture(6)]],
        texture2d<float> map [[texture(0)]], sampler s [[sampler(0)]]) {
    if (fit.aperture.w > 0) return fitted_skin(surface,camera,environment,profile,fit,map,pigment,detail,masks,s,1.0f,1.0f);
    return skin_response(surface, camera, environment, profile, map, s, 1.0f, fit);
}

// The posed character already casts into this map. Bias the sample origin
// away from the skin and use a small weighted kernel for the studio key.
// Retain indirect light and the local rim. No extra pass or temporal state.
static float portrait_visibility_at(float3 world, constant float4x4 &projection,
                                 constant float4 &parameters, depth2d<float> depth) {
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
    return 1.0f-saturate(occlusion);
}

static float portrait_visibility(SkinSurface surface, constant float4x4 &projection,
                                 constant float4 &parameters, depth2d<float> depth) {
    float3 n = environment_normal(surface.normal);
    return portrait_visibility_at(surface.world + n * (1.8f * parameters.z),projection,parameters,depth);
}

fragment float4 portrait_skin_receiver(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float4 *profile [[buffer(9)]],
        constant float4x4 &projection [[buffer(3)]], constant float4 &parameters [[buffer(4)]],
        depth2d<float> depth [[texture(3)]],
        constant PortraitFit &fit [[buffer(11)]],
        texture2d<float> pigment [[texture(4)]], texture2d<float> detail [[texture(5)]],
        texture2d<float> masks [[texture(6)]],
        texture2d<float> map [[texture(0)]], sampler s [[sampler(0)]]) {
    float visibility = portrait_visibility(surface,projection,parameters,depth);
    if (fit.aperture.w > 0) {
        float opposite = 0;
        if (fit.response.w > 1.5f && fit.aperture.w == 1) {
            // Look up incident light on the opposite side of the measured
            // layer. More distant blockers must still suppress transmission.
            float4 g = surface.gradients();
            float t = sample_mapped(detail,s,surface.center().uv,&g).b;
            float3 n = environment_normal(surface.normal);
            float3 l = directionalLightDirection(camera,float3(0,0,1));
            if (t > 0 && dot(n,l) < 0) {
                float thickness = min(.012f,-.0024f*log(max(t,.001f)));
                float3 entry = surface.world - n * (thickness + 1.8f * parameters.z);
                opposite = portrait_visibility_at(entry,projection,parameters,depth);
            }
        }
        return fitted_skin(surface,camera,environment,profile,fit,map,pigment,detail,masks,s,visibility,opposite);
    }
    return skin_response(surface, camera, environment, profile, map, s, visibility, fit);
}

// Refract the view ray through the fitted cap and intersect an iris plane.
// Keep pigment in the original radial chart. Sample fibers in a circular
// frame instead of a polar angle so neither eye has a seam at the temple.
// All radial detail follows dilation. Fade each scale before it aliases.
static float3 portrait_iris(texture2d<float> map, sampler s, float2 axis, float radial,
                             float pupil, float aa, float side) {
    float fine = 1-smoothstep(.006f,.024f,aa);
    float middle = 1-smoothstep(.017f,.062f,aa);
    float2 phase = float2(9.f,23.f)*side;
    float spoke = portrait_noise(axis*13.f + phase);
    float rim = pupil + .017f*(spoke-.5f)*middle;
    float r = saturate((radial-rim)/(1-rim));
    float2 uv = .5f + axis*(.193f+.289f*r);
    float lod = log2(max(1.45f,aa*float(map.get_width())));
    float3 pigment = map.sample(s,uv,level(lod)).rgb;
    float2 radialChart = axis*(10.f+5.f*r)+phase;
    float patch = portrait_noise(radialChart);
    float2 bent = axis + float2(-axis.y,axis.x)*(.038f*(patch-.5f)+.015f*r);
    float bundle = portrait_noise(bent*52.f + phase + r*1.8f);
    float hairline = portrait_noise(bent*119.f + phase + r*4.2f);
    float ridge = (bundle-.5f)*middle + (hairline-.5f)*fine*.71f;
    // The collarette breaks into a raised edge, recessed crypts and a
    // denser central zone. Keep their colour tied to the supplied iris.
    float ripple = portrait_noise(radialChart*2.24f);
    float arc = r-.12f-.28f*spoke-.11f*(ripple-.5f);
    float recess = soften(arc/.092f)*smoothstep(.29f,.85f,ripple);
    float crown = soften((arc-.073f)/.047f)*(.42f+patch);
    float folds = sin(66.f*r+8.f*patch)*smoothstep(.48f,.84f,r);
    float relief = 1 + middle*(.35f*crown-.73f*recess+.10f*folds+.61f*(patch-.5f));
    float fringe = 1-smoothstep(-.11f,.12f,arc);
    float3 iris = pigment*(.92f+1.12f*ridge)*relief;
    iris *= 1 - float3(.14f,.24f,.28f)*fringe;
    iris *= 1 - .67f*smoothstep(.77f,1.015f,radial+.034f*ridge);
    float border = aa+.011f;
    return mix(float3(.001f,.0008f,.0006f),iris,smoothstep(rim-border,rim+border,radial));
}

// A few warm capillaries in the globe's own frame. Their visibility
// increases toward the corners, independent of the iris displacement.
static float3 portrait_sclera(float2 globe, float side, float aa, float edges) {
    float2 g = globe + float2(side*3.f,7.f);
    float coarse = portrait_noise(g*5.f);
    float fine = portrait_noise(g*float2(14.f,22.f));
    float arch = globe.y + .055f*fine + .21f*coarse + .14f*globe.x;
    float fork = .6f*smoothstep(.37f,.85f,abs(globe.x))*(coarse-.3f);
    float2 paths = abs(fract(5.8f*float2(arch,arch+fork))-.5f);
    float2 veins = 1-smoothstep(.004f,.065f,paths);
    float density = (veins.x+.65f*veins.y)*smoothstep(.31f,.72f,fine);
    density *= (1-smoothstep(.007f,.035f,aa))*edges;
    float3 white = float3(.57f,.50f,.455f)*(1 - float3(.18f,.41f,.47f)*edges);
    white *= 1-float3(.052f,.25f,.29f)*density;
    return white*(.91f+.105f*coarse+.075f*fine);
}

// Normalized by the iris radius. The parabolic cap meets the iris plane
// at 1.25 radii. Find where a parallel beam enters for this point on the
// iris. Account for both projected area and compression of the ray bundle.
static float iris_irradiance(float2 target, float3 l, float depth) {
    const float eta = 1.f/1.376f;
    float k = depth / (1.25f*1.25f);
    float2 u = target + (.85f - .32f*l.z) * l.xy * max(0.f,depth-k*dot(target,target));
    float flux = 0.f;
    for (uint i=0; i<5; ++i) {
        float z = depth-k*dot(u,u);
        float2 m = 2.f*k*u;
        float area2 = 1.f+dot(m,m);
        float projection = dot(m,l.xy)+l.z;
        // Inside direction toward the surface is eta*l + b*(m,1).
        float c = eta*projection;
        float root = sqrt(c*c + (1.f-eta*eta)*area2);
        float b = (root-c)/area2;
        float2 w = eta*l.xy+b*m;
        float inverseZ = 1.f/max(.12f,eta*l.z+b);
        float2 slope = w*inverseZ;
        float2 delta = u-z*slope-target;
        // Differentiate the unit-length constraint and the projected hit.
        float2 gradient = (-2.f*k*b/root)*w;
        float h = z*inverseZ;
        float2x2 j = float2x2(1.f-2.f*h*k*b)
                   + float2x2(m.x*slope,m.y*slope)
                   - float2x2(gradient.x*(m-slope),gradient.y*(m-slope))*h;
        float det = determinant(j);
        if (i<4) {
            float2 step = float2(j[1].y*delta.x - j[1].x*delta.y,
                                 j[0].x*delta.y - j[0].y*delta.x)/max(.04f,det);
            u -= step * rsqrt(max(1.f,4.f*dot(step,step)));
        } else {
            float cosIn = saturate(projection*rsqrt(area2));
            float fresnel = .02504f + .97496f*pow(1.f-cosIn,5.f);
            float coverage = smoothstep(0.f,.018f,z) * smoothstep(0.f,.052f,det);
            coverage *= 1.f - smoothstep(.001f,.010f,length(delta));
            flux = coverage*min(3.f,max(0.f,projection)*(1.f-fresnel)/max(.04f,det));
        }
    }
    return flux;
}

static float portrait_panel(float3 l, float3 reflected, float3 guide, bool chart) {
    float3 horizontal = environment_normal(cross(abs(l.y)<.99f ? float3(0,1,0) : float3(1,0,0),l));
    float2 q = float2(dot(reflected,horizontal),dot(reflected,cross(l,horizontal)));
    // Integrate a compact rectangular source in reflected light space.
    // A single divided reflection replaces disconnected modulated dots.
    // Broaden and attenuate it with the pixel footprint at a distance.
    float elevation = chart ? smoothstep(.38f,.77f,l.y) : smoothstep(.53f,.82f,l.y);
    float2 offset = float2(0,(chart ? .29f : .21f)*elevation);
    float2 extent = float2(.143f,.097f+.16f*elevation);
    float2 panel = (q+offset) / extent;
    // The fitted cap tilt uses position derivatives. Estimate its footprint
    // on the smooth globe to avoid differentiating those derivatives.
    float2 base = float2(dot(guide,horizontal),dot(guide,cross(l,horizontal)));
    float2 spread = fwidth((base+offset)/extent);
    float2 size = rsqrt(1+.35f*spread*spread);
    float2 a = abs(panel)*size;
    float edge = length(max(a-.41f,0.f));
    float bar = (1-smoothstep(.036f,.18f,abs(panel.x+.31f))) * smoothstep(.35f,.88f,size.x);
    float highlight = (1-smoothstep(.13f,.61f,edge)) * size.x*size.y * (1-.64f*bar);
    // At high incident angles the brightest part may pass behind the lid.
    // Keep a dimmer, wider skirt from the lower part of the same area light.
    float2 spill = (q+float2(0,.24f))/float2(.17f,.22f);
    float skirt = exp2(-2.6f*dot(spill,spill))*smoothstep(.39f,.76f,l.y);
    // A world-up panel has no unique heading at the poles. Resolve a
    // circular source before the tangent frame changes, with a footprint
    // independent of either panel axis.
    float pole = smoothstep(.90f,.984f,abs(l.y));
    float3 span = fwidth(guide)/.126f;
    float cover = 1.f/(1.f+.175f*dot(span,span));
    float disk = cover*exp2(-2.32f*cover*dot(reflected-l,reflected-l)/(.126f*.126f));
    return mix(highlight+.128f*skirt,disk,pole);
}

// Reconstruct the radial direction of a texture-space iris on a curved
// eye. Solve the screen-space UV Jacobian before projecting onto the
// tangent plane. Fall back to the authored normal at a seam or edge.
static float3 corneal_tilt(float2 radial, float4 g, float3 n, float3 dx, float3 dy) {
    float det = g.x*g.w - g.y*g.z;
    float quality = abs(det)/max(1.e-16f,length(g.xy)*length(g.zw));
    float x = radial.x*g.w - radial.y*g.z;
    float y = radial.y*g.x - radial.x*g.y;
    float3 ray = (x*dx + y*dy)*sign(det);
    ray -= dot(ray,n)*n;
    float magnitude = dot(ray,ray);
    float radius = length(radial);
    float gain = smoothstep(.12f,.48f,quality) * (1-smoothstep(.78f,1.33f,radius));
    return ray * (gain*min(.27f,.24f*radius)*rsqrt(max(1.e-22f,magnitude)));
}

// The authored radial map contains pigment; the film and glints stay on
// the moving outer surface. A single chart is shared by cap and sclera.
static float4 fitted_eye(SkinSurface surface, constant Camera &camera, constant float4 *environment,
                         constant PortraitFit &fit, texture2d<float> map, sampler s, float coat, float visibility) {
    Varying p = surface.center();
    float3 center = portrait_side(p.tangent.xyz,fit);
    float3 local = p.tangent.xyz - center;
    bool optics = fit.eyes.w > 0.f;
    float3 n = environment_normal(p.normal);
    float3 v = environment_normal(optics ? -p.eyeRelative : camera.eye.xyz-p.world);
    float3 l = directionalLightDirection(camera,float3(0,0,1));
    float3 radiance = directionalLightRadiance(camera,float3(0)) * visibility;
    // The mapping is a rigid rotation. Recover its axes from world and
    // local differentials without assuming a particular camera or head yaw.
    float3 point = optics ? p.eyeRelative : p.world;
    float3 dx = dfdx(point), dy = dfdy(point);
    float3 ax = dfdx(local), ay = dfdy(local);
    float3 tangent = environment_normal(1e4f*dx);
    float3 binormal = environment_normal(cross(tangent,dy)*1e4f);
    float3 tx = environment_normal(1e4f*ax);
    // Under magnification, the area of a pixel can fall below the
    // normalizer's floor long before its axes do. Use projected axis
    // lengths in both spaces and fade if even those become unresolved.
    float3 localY = cross(tx,ay);
    float3 bz = optics ? environment_normal(localY*1e4f) : environment_normal(cross(ax,ay)*1.e8f);
    float confidence = 1.f;
    if (optics) {
        float3 worldY = cross(tangent,dy);
        float width2 = min(dot(dx,dx),dot(ax,ax));
        float height2 = min(dot(worldY,worldY),dot(localY,localY));
        confidence = smoothstep(1.e-16f,1.6e-15f,min(width2,height2));
    }
    float3 bitangent = cross(binormal,tangent);
    // A mirrored placement reverses the cross product normal to the
    // triangle. Tangent and bitangent themselves follow the placement.
    if (optics && (p.surface & portrait_mirrored) != 0) binormal = -binormal;
    float3 ray = refract(-v,n,1.f/1.376f);
    float3 localRay = dot(ray,tangent)*tx + dot(ray,binormal)*bz
                    + dot(ray,bitangent)*cross(bz,tx);
    float radius = fit.right.w;
    // The fitted pigment shell peaks 0.78 mm in front of the globe.
    float depth = optics ? clamp(local.z - (fit.left.w + .00078f - fit.eyes.w),0.f,fit.eyes.w)
                         : clamp(local.z - (fit.left.w - .00215f),0.f,.0036f);
    float2 offset = localRay.xy * (depth*confidence) / max(.45f,-localRay.z);
    float2 xy = (local.xy + offset) / radius;
    float radial = length(xy);
    float pupil = mix(.215f,.54f,fit.eyes.z);
    float2 axis = xy / max(radial,.0001f);
    float aa = clamp(.57f * max(length(ax),length(ay)) / radius,.004f,.16f);
    float side = center.x == fit.left.x ? -1.f : 1.f;
    float3 iris = portrait_iris(map,s,axis,radial,pupil,aa,side);
    float3 aimed = snapshot_rotate(local, side < 0 ? fit.negativeRotation : fit.positiveRotation);
    float edges = smoothstep(.41f,.94f,abs(aimed.x/fit.left.w));
    float3 white = portrait_sclera(local.xy/fit.left.w,side,aa,edges);
    float3 albedo = mix(iris,white,smoothstep(.945f-aa,1.07f+aa,radial));
    float uLid = side*aimed.x/fit.aperture.x;
    float shape = saturate(1-uLid*uLid);
    float closure = side < 0 ? fit.eyes.x : fit.eyes.y;
    float canthus = (-.0012f+.0006f*uLid)*(1-shape);
    float2 apertureCenter = side < 0 ? fit.margins.xy : fit.margins.zw;
    float top = apertureCenter.x*shape + canthus;
    float bottom = apertureCenter.y*shape + canthus;
    float height = aimed.y;
    float upper = smoothstep(-.0006f,.0062f,top-height);
    float lower = smoothstep(-.0005f,.0029f,height-bottom);
    float aperture = (.24f+.76f*upper)*(.58f+.42f*lower)*(1-.53f*edges);
    float meniscus = soften((height-bottom-.00021f)/.00021f)*(1-closure);
    float nasal = smoothstep(.56f,.92f,-uLid);
    albedo = mix(albedo,float3(.47f,.17f,.145f),nasal);
    float3 reflected = reflect(-v,n);
    float facing = saturate(dot(l,reflected));
    float nv = saturate(dot(v,n));
    float film = .024f + .976f*pow(1-nv,5.f);
    float source = portrait_panel(l,reflected,reflected,false);
    float3 key = radiance*(.72f*source+.081f*pow(facing,39.f))*facing;
    // Suppress the opaque substrate's grazing reflection. The outer tear film
    // owns this lobe, including the narrow return at the lower margin.
    // Apply the key to the iris only on the front cap. The same chart
    // can be sampled on the posterior surface of a complete globe.
    float transfer = 0.f;
    float3 focused = 0.f;
    if (optics && hasConfiguredDirectionalLight(camera) && radial < 1.1f && aa < .12f) {
        float3 localKey = dot(l,tangent)*tx + dot(l,binormal)*bz
                        + dot(l,bitangent)*cross(bz,tx);
        float focus = smoothstep(.04f,.33f,localKey.z)*smoothstep(.025f,.15f,nv);
        focus *= smoothstep(0.f,.12f*fit.eyes.w,depth);
        focus *= confidence;
        focus *= (1.f - smoothstep(.035f,.12f,aa))*(1.f-nasal);
        transfer = focus * (1.f-smoothstep(.92f-aa,1.04f,radial));
        if (transfer > 0.f) {
            float energy = iris_irradiance(xy,localKey,fit.eyes.w/radius);
            focused = p.color.rgb*iris*(energy*(1.f-film)/M_PI_F)*upper*radiance;
        }
    }
    float unblocked;
    float4 lit = shade_material_normal(p,camera,float2(0,.81f),albedo,n,transfer > 0.f ? 0.f : upper*visibility,
        float3(0),float3(0),false,environment,float3(0),float2(0),nullptr,1.f,false,&unblocked);
    if (transfer > 0.f) {
        // Blend after shadowing. The opaque key takes the minimum of
        // posed and scene visibility. Scaling it before that minimum
        // would count the key twice inside a penumbra.
        float3 opaque = material_direct(n,v,l,p.color.rgb*albedo,0.f,.81f);
        opaque *= directionalLightRadiance(camera,float3(0))*min(upper*visibility,unblocked);
        lit.rgb += mix(opaque,focused*unblocked,transfer);
    }
    float broad = pow(saturate(dot(reflected,normalize(.42f*l+float3(0,.35f,1)))),16.f);
    float open = smoothstep(0.f,.0014f,top-height)*smoothstep(0.f,.0008f,height-bottom);
    float3 window = radiance*(film*max(0.f,reflected.y+.24f)*.42f+.022f*broad);
    float3 gloss = (key + window) * nv * coat * (.34f+.66f*upper) * open;
    float ripple = portrait_noise(float2(62.f*uLid,side));
    gloss += meniscus*radiance*coat*(.004f+.047f*pow(nv,4.f))*(.32f+.93f*ripple);
    float3 body = max(float3(0),lit.rgb-float3(.012f)) * aperture;
    return portrait_finish(body+gloss*unblocked,p,camera,environment);
}

fragment float4 portrait_eye_receiver(
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float2 &coat [[buffer(8)]],
        constant float4x4 &projection [[buffer(3)]], constant float4 &parameters [[buffer(4)]],
        constant PortraitFit &fit [[buffer(11)]], depth2d<float> depth [[texture(3)]],
        texture2d<float> map [[texture(0)]], sampler s [[sampler(0)]]) {
    float visibility = portrait_visibility(surface,projection,parameters,depth);
    return fitted_eye(surface,camera,environment,fit,map,s,coat.x,visibility);
}

// A glossy eye over an opaque iris. Approximate a broad rectangular source
// around the key. Its reflection moves with the view, gaze and light.
// Give the pupil, pigment, limbal rim and reflection separate ranges.
// An exposed grey source map and a large tint must never combine into
// a self-luminous iris. The light panel and bounce are added afterwards.
static float3 chart_iris(float3 base, float2 offset, float2 radii, float lid,
                         constant PortraitFit &fit, float footprint) {
    float radius = length(offset);
    float u = saturate((radius-radii.x)/(radii.y-radii.x));
    float a = atan2(offset.y,offset.x+1e-7f);
    float phase = 7.3f*fit.optics.z;
    float2 arc = float2(cos(a),sin(a));
    float strand = portrait_noise(arc*35.f+phase+u*2.3f);
    float tuft = portrait_noise(arc*13.f+phase+.58f*u);
    float resolved = 1-smoothstep(.001f,.008f,footprint);
    float collar = chart_band(u-.31f+.12f*(tuft-.5f),.105f);
    float hue = fit.optics.x;
    float3 brown = mix(float3(.024f,.010f,.006f),float3(.066f,.027f,.012f),smoothstep(-1.f,-.3f,hue));
    float3 amber = float3(.126f,.071f,.026f);
    float3 olive = float3(.066f,.087f,.052f);
    float3 blue = mix(float3(.046f,.082f,.108f),float3(.097f,.12f,.14f),smoothstep(.68f,1.f,hue));
    float3 tint = mix(brown,amber,smoothstep(-.30f,.19f,hue));
    tint = mix(tint,olive,smoothstep(.06f,.40f,hue));
    tint = mix(tint,blue,smoothstep(.37f,.68f,hue));
    float light = exp2(1.2f*fit.optics.y);
    float source = sqrt(saturate(dot(base,float3(.213f,.715f,.072f))));
    float group = 1-smoothstep(.004f,.018f,footprint);
    float radial = .76f+.33f*source+group*.42f*(tuft-.5f)+resolved*(.54f*(strand-.5f)+.21f*collar);
    float flecks = portrait_noise(arc*64.f+phase+u*float2(6.f,4.f));
    float ridge = portrait_noise(arc*22.f+float2(phase,u*11.f));
    radial += resolved*(.37f*(flecks-.5f)+.44f*(ridge-.5f));
    float rim = smoothstep(.75f+.08f*fit.optics.w,1.f,u);
    float border = (.63f+.23f*fit.optics.w)*rim;
    float3 pigment = mix(tint,amber,.22f*(1-u))*(light*radial*(1-border));
    pigment = min(pigment,float3(.23f))*lid*(.74f+.26f*lid);
    // Soften unresolved edges before handing back to the source mip.
    float blur = min(radii.x,.44f*footprint);
    float iris = 1-smoothstep(radii.y-.003f-blur,radii.y+.0015f+blur,radius);
    float pupil = 1-smoothstep(radii.x-.002f-blur,radii.x+.003f+blur,radius);
    pigment = mix(pigment,float3(.003f,.0025f,.002f),pupil);
    return mix(base,pigment,iris*(1-smoothstep(radii.y,2.f*radii.y,footprint)));
}

fragment float4 portrait_eye(
        constant float4 *pigmentMask [[buffer(10)]], constant PortraitFit &fit [[buffer(11)]],
        SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float2 &factors [[buffer(1)]],
        constant float2 &coat [[buffer(8)]], texture2d<float> map [[texture(0)]],
        sampler s [[sampler(0)]]) {
    if (fit.aperture.w == 2) return fitted_eye(surface,camera,environment,fit,map,s,coat.x,1);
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
    float cavity = 1.f;
    albedo *= mix(float3(1), float3(.91f,.86f,.83f), sclera) * (.72f + .28f * lid);
    float3 source = albedo;
    float3 tilt = float3(0);
    if (pigmentMask[1].y > 0) {
        float4 centers = pigmentMask[0];
        float radius = min(distance(opticalUV, centers.xy), distance(opticalUV, centers.zw));
        float2 bounds = pigmentMask[1].xy;
        float edge = min(0.006f, 0.25f * (bounds.y - bounds.x));
        float amount = smoothstep(bounds.x, bounds.x + edge, radius)
                     * (1 - smoothstep(bounds.y - edge, bounds.y, radius));
        if (fit.chart == 2) {
            bool first = distance(opticalUV,centers.xy) < distance(opticalUV,centers.zw);
            float2 nearest = first ? centers.xy : centers.zw;
            // Pattern and rim remain usable on the original artwork. Only
            // the finish control blends in a different optical response.
            float2 local = (opticalUV-nearest)/bounds.y;
            float2 axis = local * rsqrt(max(1e-8f,dot(local,local)));
            tilt = corneal_tilt((p.uv-nearest)/bounds.y, g, n, dfdx(p.world), dfdy(p.world));
            float visible = 1-smoothstep(.001f,.007f,footprint);
            float stripe = portrait_noise(axis*25.f+length(local)*2.f)-.5f;
            float border = smoothstep(.73f,.98f,length(local));
            source *= mix(float3(1), pigmentMask[2].rgb, amount);
            source *= 1 + amount*(.52f*fit.optics.z*visible*stripe-.41f*fit.optics.w*border);
            // Use the unshifted, rotating globe chart for the sclera.
            // Keep capillaries outside the refracted iris and warm the
            // transition into the inner and outer corners of the lids.
            float2 globe = (p.uv-nearest)*(.47f/bounds.y);
            float dist = length(globe);
            float corner = smoothstep(.39f,1.02f,dist);
            float aa = footprint*.47f/bounds.y;
            float3 white = portrait_sclera(globe,first ? 1.f : -1.f,aa,corner);
            float under = smoothstep(.45f,1.f,dist);
            float upper = 1.f-smoothstep(-.38f,.015f,globe.y+.14f*globe.x*globe.x);
            cavity = (1.f-.39f*corner-.15f*under)*(.98f-.39f*upper);
            float junction = smoothstep(.7f,1.13f,abs(globe.x));
            float nasal = smoothstep(.53f,.94f,first ? globe.x : -globe.x);
            white *= mix(float3(1),float3(1.08f,.74f,.68f),junction);
            white = mix(white,float3(.34f,.127f,.087f),.53f*nasal);
            float3 scleral = white*(.79f+.21f*lid)*(.80f+.20f*saturate(albedo*1.9f));
            albedo = mix(albedo,scleral,.88f*smoothstep(.42f,.55f,dist));
            albedo = chart_iris(albedo,opticalUV-nearest,bounds,lid,fit,footprint);
            // Shade the concave pigment separately from the convex film.
            float relief = dot(tilt,l-n*dot(n,l));
            albedo *= 1.f - 1.19f*relief*(1.f-smoothstep(.84f,1.03f,length(local)));
        } else {
            albedo *= mix(float3(1), pigmentMask[2].rgb, amount);
        }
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
    if (fit.chart == 2) {
        // Bound the broad sky return separately from the reflected panel
        // so that a bright studio doesn't fill in the pupil.
        float blend = smoothstep(0.f,1.f,fit.eyeFinish);
        float reflectance = .009f+.16f*(film-.025f);
        // At close range the cap is steeper than the surrounding
        // sclera. Its reflection rides above the refracted pigment.
        float3 cap = normalize(n + tilt);
        float3 reflected = reflect(-v,cap);
        float3 radiance = directionalLightRadiance(camera,float3(0));
        float area = portrait_panel(l,reflected,r,true);
        float facing = saturate(dot(l,reflected));
        float3 scatter = environment_normal(l+float3(0,.12f,.45f));
        float window = pow(saturate(dot(reflected,scatter)),35.f);
        float skirt = .46f*pow(saturate(dot(reflected,bounce)),42.f);
        float fresnel = .025f + .975f*pow(1.f-saturate(dot(v,cap)),5.f);
        // Compress by luminance so a warm lamp retains its full hue
        // without its strongest channel suppressing the other two.
        float bright = dot(radiance,float3(.213f,.715f,.072f));
        float response = area * facing * (.390f/(1.f+.21f*bright));
        float3 shine = radiance * (coat.x * (.78f+.22f*lid) * smoothstep(.18f,.63f,nv)) *
                       (response + min(.032f,fresnel)*(window+skirt));
        float4 fitted = shade_material_normal(p,camera,float2(factors.x,max(factors.y,.76f)),albedo,n,cavity,
            float3(0),float3(0),false,environment,shine,float2(coat.x*.029f*lid,.32f),nullptr,1.f,true,
            nullptr,float2(reflectance,film),cavity);
        if (blend == 1) return fitted;
        source *= 1.0f - coat.x * lid * film;
        float4 original = shade_material_normal(p,camera,float2(factors.x,max(factors.y,.69f)),source,n,
            1.f,float3(0),float3(0),false,environment,glint,float2(coat.x*.042f*pigment.a,.32f));
        return mix(original,fitted,blend);
    }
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

struct FiberFrame { float3 normal, view; float opacity; };

static FiberFrame fiber_frame(thread SkinSurface &surface, constant Camera &camera,
                              constant float4 *environment, bool woven, bool clockwise) {
    // Strip the placement bit before any groom or shadow receiver tests.
    bool mirrored = (surface.surface & portrait_mirrored) != 0;
    float opacity = (surface.surface & portrait_ribbon) ? ribbon_coverage(surface.grainXZ * surface.position.w) : 1.f;
    surface.surface &= ~(portrait_mirrored | portrait_ribbon);
    float3 n = environment_normal(surface.normal);
    // Combed fibres must choose the same side as their diffuse bed.
    // With local lamps, subtract the eye before interpolation.
    float3 toEye = camera.eye.xyz-surface.world;
    if (woven || surface.surface != 0) {
        // A woven sheet has two sides. Select the side by winding, not
        // by a smooth normal which can cross the tangent inside a triangle.
        // Reflection reverses winding but preserves inverse-scaled normals.
        if (woven && (clockwise != mirrored)) n = -n;
        float3 view = environment_normal(environment && environment[0].x > 0 ? -surface.eyeRelative : toEye);
        // Preserve the authored outward direction at grazing incidence.
        // Reversing the whole vector here swaps reflection and transmission.
        return {skin_lobe_normal(n,view),view,opacity};
    }
    return {dot(n,toEye) < 0 ? -n : n,environment_normal(toEye),opacity};
}

// Lift the artist's constant-across lines onto the moving surface.
// Tangent sign is arbitrary on mirrored cards. Symmetric lobes keep
// their hue and width on both sides of the part.
static float4 portrait_groom(Varying p, constant Camera &camera, constant float4 *environment,
                             constant PortraitFit &fit, float4 strand, float3 n, float3 v,
                             float keyVisibility) {
    float2 flow = p.grainXZ*1000.f;
    float2 span = max(abs(dfdx(flow)),abs(dfdy(flow)));
    float tuft = groom_noise(flow,span,float2(.145f,.031f));
    float lock = groom_noise(flow,span,float2(.47f,.068f));
    float2 bent = flow + float2(.64f*tuft+.24f*lock,0);
    float line = groom_noise(bent,span,float2(1.82f,.091f));
    float hair = groom_noise(bent,span,float2(5.5f,.128f));
    float wet = saturate(.36f*fit.surface.x+.64f*fit.surface.w);
    float pattern = .24f*tuft+.23f*lock+.30f*line+.23f*hair;
    float contrast = .19f+1.55f*pattern;
    float3 pigment = strand.rgb * (contrast*contrast+.10f) * (1.f-.38f*wet);
    float roughness = .83f-.08f*wet;
    float unblocked;
    p.normal = n;
    // Looser outer fibres return more of the reflected sky at grazing
    // angles than the rough bed. Use the scene's indirect visibility.
    float nv = saturate(dot(n,v));
    float2 sky = skin_sky_return(float2(nv),float2(roughness));
    float outside = p.surface == 1 ? .25f : .52f;
    float coat = outside*(.74f+.52f*line);
    sky.x = mix(sky.x,.04f+.96f*pow(1.f-nv,5.f),coat);
    float3 bed = shade_material_normal(p,camera,float2(0,roughness),pigment,n,keyVisibility,
        float3(0),float3(0),false,environment,float3(0),float2(0),nullptr,1,false,&unblocked,sky).rgb;

    float3 d = dfdx(p.eyeRelative)*dfdy(flow.x) - dfdy(p.eyeRelative)*dfdx(flow.x);
    // The smooth lock carries the interpolated root-to-tip direction.
    // A collapsed posed edge keeps the diffuse bed.
    if (p.surface == 4) d = p.tangent.xyz;
    d -= n*dot(n,d);
    float d2 = dot(d,d);
    float3 sheen = float3(0);
    if (d2 > 1e-24f && isfinite(d2)) {
        float3 t = d * rsqrt(d2);
        float3 l = directionalLightDirection(camera,float3(0,0,1));
        float3 h = environment_normal(l+v);
        float th = saturate(abs(dot(t,h)));
        float sinTL = sqrt(saturate(1.f-dot(t,l)*dot(t,l)));
        float width = (1+.46f*wet)*(.77f+.56f*tuft);
        float cuticle = th - .074f*(lock-.5f);
        float primary = exp2(-75.f*cuticle*cuticle*width);
        float offset = th - (.14f+.06f*lock);
        float second = exp2(-26.f*offset*offset*width);
        float3 bounce = sqrt(saturate(p.color.rgb*strand.rgb));
        float facing = smoothstep(-.18f,.52f,dot(n,l))*smoothstep(.015f,.3f,dot(n,v));
        float3 highlight = facing*(.013f*primary + .023f*bounce*second);
        float through = saturate(-dot(l,v))*saturate(-dot(n,l));
        float3 scatter = through * bounce * (p.surface == 3 ? .22f:.033f);
        float variation = max(.08f,.47f*lock+.75f*line+.97f*hair-.47f);
        float3 source = directionalLightRadiance(camera,float3(0))*keyVisibility*unblocked;
        sheen = source*sinTL*strand.a*(highlight*(1+.55f*wet)+scatter)*variation;
        // Neighbouring directions can still oppose or project to zero
        // in a pose. Do not promote a cancellation residual to a highlight.
        if (p.surface == 4) sheen *= smoothstep(.01f,.25f,d2);
    }

    float rim = p.surface == 1 ? 1.f-smoothstep(.0f,6.f,abs(1000.f*p.tangent.w)) : 0;
    float scale = (p.surface == 2 || p.surface == 4) ? 1.21f : 1.f;
    float3 body = bed*float3(.53f,.46f,.42f)*(.61f+.78f*pattern)*(1.f-.17f*wet);
    float3 result = (body + sheen*scale)*(1.f-.09f*rim);
    if (p.surface == 1 && fit.roots.w > 0) {
        // Carry the same fine root field up over the lower edge of the
        // cap. Keep the coverage test identical in depth and colour.
        float3 rest = p.tangent.xyz*1000.f;
        float mm = max(length(dfdx(rest)),length(dfdy(rest)));
        float depth = 1000.f*p.tangent.w;
        RootBand band = portrait_roots(rest,depth,mm,fit);
        float tuftDepth = abs(depth)+4.f*(band.variation-.5f);
        float base = 1.f-smoothstep(.15f,8.2f,tuftDepth);
        float3 root = bed*float3(.52f,.45f,.415f)*(1.64f-1.13f*band.variation);
        result = mix(result,root,.92f*base);
    }
    return portrait_finish(result,p,camera,environment);
}

// Integral of the cloth lobe below over incoming directions, fitted
// against uniform radiance. Only the smooth sky uses this approximation.
static float woven_return(float v) {
    return saturate((.931292f + v*(12.021912f + v*(-19.618186f + 7.388047f*v)))
                   / (1.f + v*(18.946107f + v*(16.288884f - 13.139519f*v))));
}

// A short dry nap scatters at grazing angles. Fixed Charlie alpha 1/4
// with Neubelt visibility. Include N.L in the quotient so the return
// stays finite at the horizon and vanishes on the unlit side.
static float woven_key(float3 n, float3 v, float3 l, float nv) {
    float nl = saturate(dot(n,l));
    float3 h = l+v;
    float d2 = dot(h,h);
    if (nl <= 0 || d2 < 1e-8f) return 0;
    float nh = dot(n,h);
    float sin2 = saturate(1.f-nh*nh/d2);
    return .238732415f*sin2*sin2*(nl/max(1e-7f, nv+nl*(1.f-nv)));
}

// Project the two thread directions on each of the three neutral planes.
// The bind normal blends the planes. UV seams, joint rotation and moving
// the actor in the world do not change the weave phase.
static float woven_threads(float3 cycles, float2 normalSquared) {
    float3 w = saturate(float3(normalSquared,1.f-normalSquared.x-normalSquared.y));
    float3 top = cos(6.2831853f*cycles);
    float3 under = sin(3.14159265f*cycles);
    float3 height = .35f*(top.yzx+top.zxy) + .30f*under.yzx*under.zxy;
    return dot(w,height);
}

static float4 portrait_fabric(Varying p, constant Camera &camera, constant float4 *environment,
                              constant PortraitFit &fit, float3 pigment, float roughness,
                              float3 n, float3 v, float keyVisibility) {
    float3 rest = 1000.f*clamp(p.tangent.xyz,-32.f,32.f);
    float pitch = fit.textile.x;
    float span = max(length(dfdx(rest)),length(dfdy(rest)));
    float relief = fit.textile.y*(1.f-smoothstep(.17f,.48f,span/pitch));
    float2 chart = rest.xy + rest.z*float2(.39f,-.67f);
    float broad = portrait_noise(chart*.014f);
    float dyeing = portrait_noise(chart*.062f);
    float absorb = saturate(fit.surface.w*(.58f + .54f*broad + .30f*dyeing));
    float soil = fit.surface.z*smoothstep(.50f,.85f,broad+.10f*dyeing);
    float yarn = woven_threads(rest/pitch,p.grainXZ);
    float stain = fit.textile.w*absorb;
    float crease = soften(3.7f*sin(.085f*chart.y + 4.2f*broad + .019f*chart.x))
                 * smoothstep(.32f,.93f,dyeing);
    float height = .48f*crease + .13f*broad + .08f*dyeing;
    // Differentiate the unfiltered signal only. The pixel footprint
    // already contains screen derivatives.
    float3 dx = dfdx(p.eyeRelative), dy = dfdy(p.eyeRelative);
    float3 gx = cross(dy,n), gy = cross(n,dx);
    float det = dot(dx,gx);
    float3 slope = (gx*dfdx(height) + gy*dfdy(height))*(1.f-smoothstep(2.f,7.f,span));
    slope += (gx*dfdx(yarn) + gy*dfdy(yarn))*(pitch*.052f*relief);
    slope *= .001f*sign(det)/max(abs(det),1e-10f);
    // Compress the relief near a silhouette. The surface-gradient
    // denominator vanishes as the smooth normal approaches a tangent.
    slope *= smoothstep(.24f,.64f,saturate(dot(n,v)));
    n = skin_lobe_normal(environment_normal(n + clamp(slope,-.28f,.28f)),v);
    float3 dye = mix(pigment,float3(.055f,.034f,.018f),soil*.58f);
    dye *= (.96f + .09f*dyeing + .17f*yarn*relief - .14f*crease)*(1.f-stain);

    // Saturated fibre darkens the underlying dye and loses some fuzz.
    // Do not add a sheet of clearcoat over the whole garment.
    float r = clamp(.45f + .53f*roughness - .12f*absorb, .56f, .91f);
    float mixWeight = .18f*fit.textile.z*(1.f-.73f*absorb);
    float nv = saturate(dot(n,v));
    float2 sky = skin_sky_return(float2(nv),float2(r));
    sky.x = mix(sky.x,woven_return(nv),mixWeight);
    // Reuse common ambient, local lights and blocker traversal. Set the
    // directional visibility to zero here and compose the key once below.
    float unblocked;
    float3 bed = shade_material_normal(p,camera,float2(0,r),dye,n,0,float3(0),float3(0),
        false,environment,float3(0),float2(0),nullptr,1.f,false,&unblocked,sky).rgb;
    float3 l = directionalLightDirection(camera,float3(-.64f,.74f,.33f));
    float3 direct = material_direct(n,v,l,p.color.rgb*dye,0,r);
    float3 key = mix(direct,float3(woven_key(n,v,l,nv)),mixWeight);
    bed += key * directionalLightRadiance(camera,float3(3)) * min(keyVisibility,unblocked);
    return portrait_finish(bed,p,camera,environment);
}

static float4 fiber_response(SkinSurface surface, constant Camera &camera, constant float4 *environment,
                             constant float2 &factors, constant PortraitFit &fit, texture2d<float> map,
                             float keyVisibility, FiberFrame frame) {
    Varying p = surface.center();
    // Estimate the footprint before alpha rejection. On narrow cards use
    // this triangle's taps rather than a neighbouring ribbon's UV.
    float width = 0;
    if (fit.chart == 3) {
        float3 q = (p.tangent.xyz-fit.chartOrigin.xyz)/float3(fit.chartOrigin.w,fit.proportions.xy);
        float root = q.x+.27f*q.y+.09f*q.z;
        float sweep = root+.20f*sin(.74f*(q.y-.35f*q.z)+.39f*root);
        width = max(abs(dfdx(sweep)),abs(dfdy(sweep)));
    } else if (fit.chart == 4 || fit.chart == 5) {
        float4 g = surface.gradients();
        float k = .20f*cos(.74f*p.uv.y*3.5f+.39f*p.uv.x*9.f);
        float2 slope = float2((1.f+.39f*k)*9.f,.74f*k*3.5f);
        width = max(abs(dot(slope,g.xy)),abs(dot(slope,g.zw)));
    }
    float4 strand = fiber_sample(surface, map);
    float3 n = frame.normal, v = frame.view;
    if (fit.chart >= 3 && fit.chart <= 5) {
        float3 q = (p.tangent.xyz-fit.chartOrigin.xyz)/float3(fit.chartOrigin.w,fit.proportions.xy);
        float grey = saturate(fit.detail.w*.8f+smoothstep(.24f,1.05f,fit.proportions.z)*.85f);
        // The cap and its finer groom share a stable root-to-tip flow.
        // Filter unresolved strands back to the local average.
        bool shell = fit.chart == 3;
        bool brows = fit.chart == 5;
        float temple = smoothstep(4.7f,7.4f,abs(q.x))*(1-smoothstep(3.f,9.f,q.y));
        if (fit.groom.x > 0) temple = 0;
        grey = saturate(grey*(brows ? .5f : .94f+temple*.5f));
        float root = shell ? q.x+.27f*q.y+.09f*q.z : p.uv.x*9.f;
        float along = shell ? q.y-.35f*q.z : p.uv.y*3.5f;
        float sweep = root+.20f*sin(.74f*along+.39f*root);
        float fiber = portrait_noise(float2(sweep*14.f,along*.45f));
        float group = portrait_noise(float2(sweep*2.6f,along*.32f));
        float high = 1-smoothstep(.017f,.09f,width);
        float threadTone = (fiber-.5f)*high+.34f*(group-.5f);
        float sliver = smoothstep(.94f-grey,1.f-grey,group*.5f+fiber*.5f);
        sliver = mix(grey,sliver,.71f*high);
        float lum = dot(strand.rgb,float3(.213f,.715f,.072f));
        float3 tint = max(p.color.rgb,.001f);
        float3 original = strand.rgb*tint;
        float3 pigment = original * (shell ? .79f : .91f);
        if (shell) {
            // Reduce broad painted stripes that disagree with the groom.
            pigment = fit.groom.x > 0 ? tint*float3(.042f,.027f,.020f)*(.54f+.43f*lum) :
                mix(pigment, tint*float3(.31f,.245f,.21f),.5f);
        }
        if (fit.groom.x > 0 && !brows && !shell) {
            // The old atlas supplies a light-to-dark dye palette to support
            // the fixed cut. Recomb that variation into narrower highlights
            // and darker roots on the independently shaped guide groups.
            float u = p.uv.x*512.f;
            float detail = portrait_noise(float2(u*.74f,p.uv.y*4.7f));
            float visible = 1-smoothstep(.032f,.11f,width);
            float streak = saturate(.46f + visible*(detail-.46f));
            float locks = portrait_noise(float2(u*.19f,p.uv.y*3.7f));
            float clump = (locks-.5f)*(1-smoothstep(.073f,.26f,width));
            float dye = max(.25f,.63f+.53f*sqrt(lum)+.94f*(streak-.48f)+.74f*clump);
            float rooted = .38f+.62f*smoothstep(.05f,.16f,p.uv.y);
            pigment = tint*float3(.065f,.042f,.029f)*dye*rooted;
            sliver = mix(grey, smoothstep(.77f-grey,1.2f-grey,detail*.72f+.28f*group),.65f*visible);
            sliver *= .66f+.34f*rooted;
        }
        float3 greyPigment = float3(.28f,.27f,.25f)*(.63f+.37f*lum);
        p.color.rgb = float3(1);
        float3 groom = saturate(mix(pigment,greyPigment,sliver)*(.94f+.63f*threadTone));
        float blend = !brows && fit.groom.x > 0 ? 1.f : smoothstep(0.f,.26f,grey);
        strand.rgb = mix(original,groom,blend);
    }
    if (fit.aperture.w > 0) p.normal = n;
    if (fit.aperture.w == 4 && p.surface != 0) {
        return portrait_groom(p,camera,environment,fit,strand,n,v,keyVisibility);
    }
    if (fit.aperture.w == 8) {
        if (fit.textile.x > 0) {
            return portrait_fabric(p,camera,environment,fit,strand.rgb,factors.y,n,v,keyVisibility);
        }
        // Low-frequency creases and a much finer weave follow the rest
        // coordinates even as the cloth and skeleton move independently.
        float3 rest = p.tangent.xyz*1000.f;
        float2 plane = rest.xy + rest.z*float2(.26f,.42f);
        float footprint = max(length(dfdx(rest)),length(dfdy(rest)));
        float broad = portrait_noise(plane*.016f);
        float shadow = portrait_noise(plane*.049f);
        float bend = sin(.057f*plane.y + .026f*plane.x + 3.f*broad);
        float fold = soften((bend - .35f)*5.f) * smoothstep(.35f,.83f,broad);
        float yarn = cos(plane.x*9.3f)*sin(plane.y*10.4f);
        float detail = 1-smoothstep(.13f,.39f,footprint);
        float weave = yarn*detail;
        float wet = saturate(fit.surface.w * (.79f + .52f*shadow));
        float soil = fit.surface.z * smoothstep(.51f,.88f,broad+.10f*shadow);
        float height = .38f*fold + .065f*shadow;
        float3 dx = dfdx(p.world), dy = dfdy(p.world);
        float3 gx = cross(dy,n), gy = cross(n,dx);
        float det = dot(dx,gx);
        float3 slope = gx*dfdx(height)+gy*dfdy(height);
        slope += (gx*dfdx(yarn)+gy*dfdy(yarn))*(.014f*detail);
        slope *= .001f*sign(det)/max(abs(det),1e-10f);
        n = environment_normal(n+clamp(slope,-.24f,.24f));
        float3 dye = mix(strand.rgb,float3(.055f,.034f,.018f),soil*.58f);
        dye *= .96f+.08f*shadow+.065f*weave-.23f*fold-.38f*wet;
        float rough = clamp(factors.y+.1f-.35f*wet,.29f,.88f);
        float4 cloth = shade_material_normal(p,camera,float2(0,rough),dye,n,keyVisibility,float3(0),float3(0),
            false,environment,float3(0),float2(.18f*wet,.27f),nullptr,1.f,false);
        return portrait_finish(cloth.rgb,p,camera,environment);
    }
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
    if ((fit.chart == 3 || fit.chart == 4) && fit.groom.x > 0) {
        // The combed lining sits behind the moving locks. Its rough,
        // occluded pigment must not turn into a glossy sheet at a turn.
        bool lining = fit.chart == 3;
        float cavity = lining ? .61f : .54f+.35f*smoothstep(.051f,.146f,p.uv.y);
        float shine = lining ? .24f : .42f+.91f*strand.a;
        float unblocked;
        float3 light = shade_material_normal(p,camera,factors,strand.rgb,n,cavity*keyVisibility,
            float3(0),float3(0),false,environment,float3(0),float2(0),nullptr,1.f,false,&unblocked,
            float2(lining ? .006f : .011f),cavity).rgb;
        return portrait_finish(light + highlight*(shine*keyVisibility*unblocked),p,camera,environment);
    }
    if (fit.aperture.w == 3 || fit.aperture.w == 4) {
        // A combed underlayer, directional clumps and a finer strand scale.
        // Use the neutral head frame when the scalp has no authored UVs.
        float3 root = (p.tangent.xyz - .5f*(fit.left.xyz+fit.right.xyz))*1000.f;
        float lateral = sqrt(root.x*root.x+25.f);
        float lift = root.y+.6f*root.z;
        float wave = 1.1f*sin(root.z*.059f+root.x*.027f);
        float across = lift-.30f*lateral-.0019f*lateral*lateral+wave;
        float along = lateral-.59f*root.z;
        float2 uv = float2(across,along);
        float braid = 1-smoothstep(-48.f,-25.f,root.y);
        uv = mix(uv,float2(p.uv.y*51.f,p.uv.x*310.f),braid);
        float width = max(.001f,fwidth(uv.x));
        float flow = portrait_noise(uv*float2(.112f,.025f));
        float twist = .86f*flow + .75f*portrait_noise(uv*float2(.31f,.052f));
        float streak = portrait_noise(float2((uv.x+twist)*1.24f,uv.y*.061f));
        float wisp = portrait_noise(float2((uv.x+twist)*4.6f,uv.y*.12f));
        streak = mix(streak,.5f,smoothstep(.38f,.95f,width));
        wisp = mix(wisp,.5f,smoothstep(.085f,.32f,width));
        // A constant-across tangent in the moving surface, including the
        // braid's authored longitudinal chart. Carry its sign through turns.
        float3 d = dfdx(p.world)*dfdy(uv.x) - dfdy(p.world)*dfdx(uv.x);
        float3 shaft = environment_normal(d*1.e7f);
        float th = clamp(dot(shaft,h),-1.f,1.f);
        float primary = pow(saturate(1-th*th),64.f);
        float secondary = pow(saturate(1-(abs(th)-.18f)*(abs(th)-.18f)),18.f);
        float glancing = sqrt(saturate(1-dot(shaft,l)*dot(shaft,l)));
        float bands = (.28f + .74f*flow + .42f*streak + .30f*wisp);
        float unblocked;
        float3 pigment = strand.rgb * (bands*bands + .045f);
        float3 light = shade_material_normal(p,camera,float2(0,.82f),pigment,n,keyVisibility,
            float3(0),float3(0),false,environment,float3(0),float2(0),nullptr,1.f,false,&unblocked).rgb;
        float3 incident = directionalLightRadiance(camera,float3(0)) * keyVisibility * unblocked;
        float3 key = incident*(.012f*primary + .004f*secondary) * glancing;
        key *= smoothstep(-.1f,.58f,dot(n,l))*smoothstep(.0f,.25f,dot(n,v));
        float3 absorption = float3(.39f,.32f,.29f);
        float3 body = light*absorption + p.color.rgb*pigment*incident*(.12f*saturate(.4f+.6f*dot(n,l)));
        float edge = 1-smoothstep(.0f,6.f,abs(p.tangent.w*1000.f));
        float3 sheen = key * (max(0.f,streak*1.5f+.9f*wisp-.41f)) * (.25f+flow) * (1-.54f*braid);
        float wet = .36f*fit.surface.x + .64f*fit.surface.w;
        float3 shade = (body*(1-.35f*wet) + sheen*(1+.6f*wet)) * (1-.46f*edge);
        if (fit.aperture.w == 3) {
            float lash = 1-smoothstep(9.f,14.f,root.y);
            shade = mix(light*float3(.48f,.34f,.29f),light*.115f,lash);
        }
        return portrait_finish(shade,p,camera,environment);
    }
    return shade_material_normal(p, camera, factors, strand.rgb, n, 1.0f, float3(0), float3(0),
                                 false, environment, highlight);
}

fragment float4 portrait_fiber(
        bool clockwise [[front_facing]], SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float2 &factors [[buffer(1)]],
        constant PortraitFit &fit [[buffer(11)]], texture2d<float> map [[texture(0)]]) {
    FiberFrame frame = fiber_frame(surface,camera,environment,fit.textile.x > 0,clockwise);
    float4 color = fiber_response(surface,camera,environment,factors,fit,map,1,frame);
    return float4(color.rgb,frame.opacity);
}

fragment float4 portrait_fiber_receiver(
        bool clockwise [[front_facing]], SkinSurface surface [[stage_in]], constant Camera &camera [[buffer(0)]],
        constant float4 *environment [[buffer(2)]], constant float2 &factors [[buffer(1)]],
        constant float4x4 &projection [[buffer(3)]], constant float4 &parameters [[buffer(4)]],
        constant PortraitFit &fit [[buffer(11)]], depth2d<float> depth [[texture(3)]],
        texture2d<float> map [[texture(0)]]) {
    FiberFrame frame = fiber_frame(surface,camera,environment,fit.textile.x > 0,clockwise);
    float3 bias = frame.normal;
    // A two-sided card receives any transmitted lobe from the side
    // facing the key. A view-side offset can put it behind its own depth.
    if (surface.surface != 0 && dot(bias,directionalLightDirection(camera,float3(0,0,1))) < 0) {
        bias = -bias;
    }
    float3 receiver = surface.world + bias * (1.8f * parameters.z);
    float visibility = portrait_visibility_at(receiver,projection,parameters,depth);
    float4 color = fiber_response(surface,camera,environment,factors,fit,map,visibility,frame);
    return float4(color.rgb,frame.opacity);
}

// Both render targets are sRGB. Filter the decoded samples in linear light.
vertex float4 portrait_resolve_vertex(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
}

fragment float4 portrait_resolve_fragment(float4 pixel [[position]],
                                           texture2d<float> image [[texture(0)]],
                                           constant uint &gaussian [[buffer(0)]]) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 size(image.get_width(),image.get_height());
    float2 centre = 2.f * pixel.xy;
    if (!gaussian) return image.sample(s, centre / size);

    // The centre is halfway between the inner texels. Move another
    // 1/8 texel outward to give each pair a 7:1 bilinear split. Four
    // lookups implement the separable [1,7,7,1]/16 kernel in one draw.
    float2 a(.625f,.625f), b(.625f,-.625f);
    return .25f * (image.sample(s, (centre-a)/size) + image.sample(s, (centre+a)/size)
                 + image.sample(s, (centre-b)/size) + image.sample(s, (centre+b)/size));
}
