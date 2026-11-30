# ADR 0006: Bounded directional-shadow reference

**Status:** Experimental and opt-in. One fixed map is an engineering reference, not cascaded shadows or production visual acceptance.

**Problem and alternatives:** The existing direct sun illuminates surfaces through occluders. A production cascaded or virtual shadow system would require broader visibility, residency, filtering and temporal decisions. Instead, add one fixed orthographic depth map at the existing renderer seam so the real caster/receiver path and its costs can be tested first. The default remains the unshadowed path.

**Decision:** `StreetDirectionalShadow` specifies a finite world-space center, a radius of 4–32 meters, and an optional receiver bias of 0–0.5 meters. The default bias is 1.25% of radius. One 512×512 depth32Float texture (1,048,576 logical bytes before driver overhead) is created once per configured renderer. Each frame the renderer draws its existing static instances, actors and optional decoration into the depth texture, then samples one hard comparison for its existing fixed sun. Ambient, emissive and the optional local point light are not shadowed. Receivers outside the fixed volume are unshadowed, and an occluder clipped from that volume cannot cast into it. Map resolution and bias trade acne against detached or missing contact shadows; there is no general bias that fixes every scene.

The texture is explicitly hazard-tracked and directly bound. Shadow-enabled encodes reject command buffers not created by the renderer's queue, so the same map can be reused by submitted frames with Metal's [tracked-resource synchronization for MTLCommandQueue](https://developer.apple.com/documentation/metal/resource-synchronization). Callers must submit successful encodes. A shadow-enabled street is rejected unless its existing geometry can be bounded to at most 64 buildings, 8 interiors, and a 256×256-meter footprint; decorative mesh limits already apply. The second geometry pass has no per-frame unbounded resource allocation and adds no dependency.

**Filtering extension:** `filtering: .filtered` opts into a maximum one-texel-radius, 3×3 visibility comparison. It retains the hard result on the lit side, reduces the radius and blend near a blocker, and preserves the hard center for a blocker that appears thinner than the kernel on opposite cardinal or diagonal taps. The blend admits at most half the direct sun where the hard center is shadowed. Receiver-plane depth gradients adjust tap depths, with a bounded slope correction; the configured receiver bias and shadow volume remain unchanged. A shadowed fragment uses at most one center comparison, one center-depth read and nine tap comparisons. The default `.hard` mode retains the original output. These are conservative reference heuristics, not a guarantee against all leakage or acne.

**Tradeoffs:** The map is fixed in world space, does not follow the camera and contains no cascades, transparency, point-light shadows or temporal stabilization. The optional filter cannot recover detail missing from the map or make quantized caster motion continuous; thin blockers and near contacts may stay hard, and some edge shadow is deliberately lightened. At grazing angles, near degenerate gradients or large coverage, the reference can show aliasing, acne, leakage or detached shadows even within validated bounds. The depth pass renders all existing opaque street geometry, including the current simplified glass-like surfaces, as opaque. These constraints make it unsuitable as a finished shadow solution. The default path allocates no shadow texture or shadow pipeline.

**Validation and review triggers:** CPU tests cover option bounds, projection, bias units, opt-in behavior and bounded scene inputs. `aegis-benchmark --shadow-check` renders original synthetic receiver and caster geometry through actual Metal, comparing disabled, clear, occluded, contact, excess-bias and outside-volume controls. It checks moving edges in both directions, a synthetic vehicle tire area and doorway, room-light independence, decoration variants, HDR resolve, instanced coexistence, queued frames and foreign-queue rejection, and reports same-scene offscreen costs. `--evidence-dir` can retain the matched synthetic images and manifest without overwriting outputs. Those fixtures do not prove contact or visual quality in any other scene. A visible motion review, production asset validation, and representative presentation measurements remain open. Revisit map coverage, cascades, bias, filtering, transparency and memory lifetimes before treating REN-011 as complete.

## View-target anchor

The native lab accepts `--shadow-lab --follow-shadow-target`. Direct clients choose `StreetDirectionalShadow.Anchor.viewTarget`. The light-plane center follows the camera target in steps of one texel (`2 × radius / 512` meters). The configured center still determines the light-axis depth interval. An invalid or out-of-range target uses the fixed projection. The caster list, receiver bias, filter selection, and logical depth allocation of 1 MiB stay the same. [Microsoft guidance on texel-aligned directional shadow maps](https://learn.microsoft.com/en-us/windows/win32/dxtecharts/common-techniques-to-improve-shadow-depth-maps#moving-the-light-in-texel-sized-increments).

Run `aegis-benchmark --shadow-check` to compare fixed, following, disabled, and absent-caster controls. The 256 × 256 fixture moves in both directions along the light plane, then checks exact return-pose pixels. Separate 1280 × 720 timings measure matched offscreen work. This single-map path establishes lateral coverage on the synthetic fixture. Multiple depth ranges, cascade seam blending, and temporal quality on an authored route remain open.

On the M1 Max release run, the fixed and following modes both darkened the center sample by 81 RGB code values at the initial pose. At ±24 m the fixed mode matched unshadowed pixels exactly and the following mode recovered the same center contrast, with 6,283 changed pixels at each offset. The control with no caster matched unshadowed pixels exactly at every pose. In one short sequential 720p run, GPU p50/p95 was 0.182/0.890 ms fixed and 0.120/0.322 ms following. A separate debug run measured 0.280/0.282 ms and 0.282/0.286 ms. These comparisons do not establish a performance gain. The background native probe completed 311 GPU commands and received 311 callbacks with zero presentation timestamps while the window was occluded.

## Two nested light-space maps

The opt-in `StreetDirectionalShadow(center:radius:biasMeters:filtering:anchor:farRadius:)`
adds a second 512 × 512 depth tile when `farRadius` is supplied. This mode
requires `.viewTarget` and bounds the far radius from twice the near radius
to 64 m. Run `aegis-demo --shadow-lab --shadow-cascades`; the existing
`--filtered-shadows` option applies to both maps.

Each map snaps its target independently to its own light-plane texel grid.
Both retain the authored light-axis center and convert the same meter bias
to their respective depth ranges. Receivers use the near map inside 75% of
its normalized extent, blend through 95%, and use the far map beyond that.
Extent includes depth coverage. The maps share a 1,024 × 512 depth atlas
and the existing queue. Scissors isolate writes and every compare tap is
clamped to its own tile. Each map draws the current bounded caster list
irrespective of camera frustum visibility. The combined logical depth
storage is 2 MiB, plus alignment and driver costs.

This is a nested coverage reference. Camera-depth split fitting, general
caster culling, adaptive coverage, and representative motion acceptance
remain open. The two maps repeat vertex submission. The filtering mode
can still lighten a contact or introduce sampling differences near the
blend; the blend reduces an abrupt map switch and cannot remove all
quantization.

The release `--shadow-check` on the M1 Max holds a ray fixed and moves the
shadow anchor across the same off-camera caster and receiver. The single
map lost center contrast at a 10 m anchor shift. The nested path kept 81
sRGB code values of hard-shadow contrast and 72 with filtering at shifts
of 10–26 m. Both maps were out of coverage at 50 m and the absent-caster
control stayed lit. The filtered wide-map test also passed on a linear HDR
target. Three queued moving-caster frames matched their serial controls,
and all 43 legacy shadow images matched the previous revision byte for byte.

With the same offscreen scene, hard one-map versus two-map GPU p50 was
0.123 → 0.136 ms at 1280 × 720 and 0.573 → 0.673 ms at 3840 × 2160.
The two-map path adds 1 MiB of logical depth storage. These numbers cover
sequential runs on a synthetic scene and do not establish displayed frame
time or temporal stability on production geometry.

## Camera-depth slices

`aegis-demo --shadow-lab --shadow-depth-slices` opts into the two camera-depth
maps. A caller sets `anchor: .cameraDepth(slices)` with a validated
`StreetDirectionalShadow.DepthSlices(splitMeters:farMeters:)`; the lab
uses a 12 m split and 56 m far distance. The nested and fixed modes remain
available. Camera-depth mode uses the unjittered camera FOV and view. The
projection encloses each frustum slice in a rounded, padded sphere, so
rotation cannot change its scale at a fixed aspect ratio. All three light
axes snap to the layer's texel size. The depth range includes 24 m of
additional caster coverage toward the sun. Receiver selection uses signed
camera-forward distance, with a shared overlap around the split and a final
fade to unshadowed at the far limit. This reuses the two 512 × 512 atlas
tiles and the established same-queue caster draw path.
[Fit, interval selection and blending reference](https://learn.microsoft.com/en-us/windows/win32/dxtecharts/cascaded-shadow-maps).

Shadow distance is game-configured. Casters beyond the fixed padding can
fall outside the depth range. Both maps submit the current caster list. Production validation still needs representative motion,
contact and off-camera geometry at multiple quality settings.

The M1 Max release fixture kept 81 sRGB code values of center shadow
contrast from 3 to 24 m, including samples on both sides of the 8 m split.
Contrast fell to 28 at 27.2 m and reached zero beyond the 28 m limit.
The absent-caster control stayed lit, the return view matched exactly, and
three queued camera-depth frames matched serial renders. All 43 legacy
PPM images matched the previous revision. On the same synthetic scene,
nested versus camera-depth filtered GPU p50 was 0.154 versus 0.144 ms
at 1280 × 720 and 0.774 versus 0.685 ms at 3840 × 2160. These serial
timings reflect the selected coverage and workload. Visible timing and
broader motion stability remain open.

## Conservative static caster selection

`aegis-demo --shadow-lab --shadow-depth-slices --shadow-caster-culling`
opts into CPU selection. The same flag works with the fixed and nested
maps. Consumers can pass `cullStaticCasters: true` in
`StreetDirectionalShadow`. Each map tests the existing static instance
bounds against its exact Metal clip volume. The camera's visibility decision
is independent so geometry off camera can still cast into the scene.
Borderline and invalid bounds remain eligible. An invalid projection keeps the original batch. If selection exceeds eight
ordered draws, the renderer coalesces the closest runs and includes the
intervening casters. Existing GPU buffers are reused.
Moving boxes and registered or deformed meshes retain their previous
submission rules.

The M1 Max release comparison kept byte-identical pixels across three
dense-scene camera poses and preserved 81 sRGB code values of center
shadow contrast from a static building outside the camera. All 43
legacy images matched the preceding revision. In the 64-building scene,
each map originally submitted 1,338 static instances. Selection reduced
that to 255 near and 442 far in eight static draws per map. The same
workload used 10 alternating warmup pairs and 120 measured pairs.

| Output size | GPU p50 all → selected | CPU encode p50 all → selected | Serial wall p50 all → selected |
| --- | ---: | ---: | ---: |
| 1280 × 720 | 0.400 → 0.372 ms | 0.021 → 0.046 ms | 0.661 → 0.661 ms |
| 3840 × 2160 | 0.895 → 0.882 ms | 0.020 → 0.046 ms | 1.175 → 1.194 ms |

The added CPU work offset the GPU savings in this fixture. Keep the option
off by default. A spatial hierarchy or GPU-driven batching should earn its
cost against this reference on a representative workload.
