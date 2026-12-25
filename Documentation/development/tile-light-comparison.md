# Bounded tile-local-light comparison candidate

[#96](https://github.com/mehul0810/aegis-engine/issues/96) requests an
equivalent-quality comparison against the existing forward local-light
strategy. `SceneTileLightPlan` prepares an opt-in CPU tile work table for
the exact existing immutable snapshot/view/layer/interpolation emitter list;
it does not introduce another light transport model or change default
forward rendering.

The candidate preserves the existing stable-ID order of at most 32
view-selected emitters. Crop the same view projection to each tile, with
a two-input-pixel guard band, and reuse the renderer's conservative
range-sphere frustum predicate. A spot contribution is enclosed in
the same sphere as its existing range; the original per-sample model still
evaluates direction and cutoff. A nonrepresentable tile projection retains
all emitters. Each tile stores one 32-bit candidate mask (including the
full 32-light case); there is no per-tile overflow/truncation behavior.
An empty list produces zero masks.

Supply the actual target width/height, one supported edge (8/16/32/64
pixels), explicit logical mask bytes and sphere-test budget. The plan
limits dimensions to 16,384, the candidate to 65,536 tiles and at most
2,097,152 sphere tests. If the mask or comparison work exceeds the
supplied budget, it retains the complete forward light list without a
tile allocation. Rebuild the plan for each exact view/frame/resize; it
does not cache a previous camera. Invalid view/aspect/dimensions reject
the plan, and the caller retains the ordinary renderer.

Use `candidateMask(pixelX:pixelY:)` to inspect the bounded work table.
`candidateRadiance(at:)` projects the same local-space surface sample
and evaluates only mask-approved emitters through
`SceneViewLocalLight.radiance(at:)`. Compare with
`forwardRadiance(at:)` using the same sample and summation order.
Outside/unrepresentable sample projection uses the complete list.
These are **unshadowed direct incident** radiance controls, not full
PBR material or transparent composition tests. Keep the full emitter
list for view-wide bounce evaluation, off-camera reflecting surfaces
and other unsupported passes. Preserve camera, lighting, depth,
materials and geometry in any future GPU comparison.

Statistics separate logical mask bytes, actually performed sphere tests,
candidate tile/emitter pairs and full forward tile/emitter pairs. The
last two are an explicit work-count proxy, not measured fragment count,
bandwidth or GPU cost. This serial CPU planar work table is a candidate
for eventual tile-aware submission; it is not yet read by the Metal
fragment loop and makes no hardware path recommendation. Continue to
use the current forward path until equivalent output, target lifetimes
and physical GPU cost establish whether introducing tile masks is
worthwhile.

Regression source compares matching incident-light samples in sparse
and overlapping configurations, uses the actual forward environment
selection as a control, exercises a near-plane light, masks, 32-light
density, empty lists, resize/extents and budget fallback. No manual
tests/builds were run per the owner's draft waiver. An independent pinned
night/interior scene, pixel agreement including transparent/reflective
passes, actual Apple GPU tile/imageblock/forward measurement, allocations
and tails on the supported physical profiles remain open. Do not promote
capability maturity from this work table.
