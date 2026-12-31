# ADR 0297: Separate an actor’s identity, family and styling

## Decision

For [#79](https://github.com/mehul0810/aegis-engine/issues/79), keep
[Cast V1](0296-character-cast.md) available and give the detailed
[Character Lab](../development/character-lab.md#generate-a-cast-from-a-few-choices)
a second, opt-in profile. Both use the same bounded integer sampler.
A game owns any profiles it develops. Core has no region catalog or
assumed relationship between geography and a person's anatomy.

### Selection

Actor IDs form groups of 32 starting at ID 1. Keep the first draw
of the first actor in each group. For each later actor, compare eight
candidates against the previous choices. Once the group is filled,
revisit each choice after the first exactly once, in order. An actor
chosen early can be too close to a later neighbour. Compare with every
other choice and keep the current one on ties. Rebuild the same group
even when the request covers only part of it. A request of 1–32 IDs
uses at most two groups and 498 proposals. The final group ends at
the largest unsigned 64-bit ID. There is no persistent identity store.

The [selection score](../../Samples/NativeWindow/CharacterPopulation.swift)
uses three comparisons. Measure the nearest difference across 17
combinations of eye, brow, nose, mouth, cheek, jaw and head proportions.
Cap each contribution. Encourage the spread of 12 individual traits
over the current and previous three people, then within each group of
four on the second pass. This reduces runs of similar mouths and noses.

Finally, compare ten cues in a frontal portrait. Eye spacing, brow
clearance, socket relief, nose and mouth position, tip shape, cheeks,
jaw, lid angle and mouth width depend on combinations of controls.
The camera follows the eyes. Moving several features up together
can leave their spacing almost unchanged. Estimate shifts relative
to that frame on the balanced candidates. Use a saturating squared
distance per cue, with a half response at 680 internal units. Count
the closest portrait twice and the next closest once. This reduces
small clusters without giving an unlimited reward to one extreme.
The integer coefficients approximate visible differences on the
three lab heads at a fixed adult age and styling. They were calibrated
on synthetic renders, using the inner face crop with its mean luminance
removed. No photos, image matching or calibration files are needed
to choose a cast at runtime.

Before the frontal comparison, ease combinations that compound across
the same area. Broad cheekbones and a high jaw angle amplify a narrow
jaw. Lip height changes where a full lower lip meets the chin. The
correction affects generated combinations before locks. Individual
sliders keep their full range.

After selection, keep the first person fixed. For each other person,
use differences from the same **unmodified** group to separate close
matches. Each nearby face contributes a signed adjustment with its
strongest effect at a small gap. Distant faces have no effect. Adjust
up to eight controls by at most seven steps within their individual
limits. This is one operation per actor. An adjustment cannot propagate
to another actor or depend on the page requested.

When a family is requested, blend a seed- and family-specific profile
into the selected face. Preserve personal asymmetry and expression.
Sample life stage, build and styling separately. Regional choices bias
the selected styling controls. Apply explicit locks last. Compare every
pair in the requested batch again after the locks. Refuse overly similar
settings without changing the seed or skipping IDs. Relatives have a
smaller separation threshold. This artistic distance is neither a
biometric comparison nor a model of biological inheritance.

After sampling, also compare the fitted skin. Take the nearest neutral
face vertex to each of 17 sculpt anchors on the current pack. Evaluate
the deformation at a common age, build and resting lip pressure. Group the displacements into
outline, orbits and brows, nose, cheeks and mouth, with equal weight for
each group. Subtract overall translation from the combined mean square.
Unrelated actors need 1.5 mm RMS across the face and two groups with
at least 1 mm RMS movement each. With an explicit family the values
are 0.65 and 0.45 mm. These lab thresholds screen out small structural
edits. They are not population statistics. Include the minimum overall
RMS in micrometres and the minimum changed group count in multi-actor
manifests. **New person** also checks the current generated actor or
non-neutral design after a project is reopened.

### Fitting

The [sculpt field](../../Samples/NativeWindow/CharacterSculpt.swift)
moves skin, eye layers and garments in the same bind coordinates.
Editing one surface need not opt a saved actor into changes to another.
Keep age, complexion, iris detail and hair treatment attached to the
original head frame through expression, gaze and camera motion. An
alternate wardrobe cook omits the original cut's baked occlusion and
uses a dedicated section of the existing strand atlas for fine clumps.
A different digest requires its own projects.

During the fitted cook, add up to 594 interior edges around the two
orbits and mouth. Partition the skin after smoothing to keep the neck
seam intact. Seat the short brow hairs and lashes on the resulting
triangles. Keep the brow atlas for the strands and leave out the
original textured plane. It could leave a second broken outline above
the eyebrow. Interpolate the final skin influences at each attachment
before extending the ribbon. Sampling a nonlinear lid weight function
again at the root let a blink pull the skin away from the hair.
The [pack regression](../../Scripts/test-character-people.py) checks
all 480 brow and 272 lash roots per model against their supporting
triangles, excluding the separate wet margin.

For the edited complexion, use the same rough-skin sky integral across
the lip seam on both charts. Narrow the ambient response and local
light aperture in the resting lip crease and under the nose. Preserve
the directional key's own visibility. This rest-space approximation
does not simulate the inside of the mouth.

Intersect the two pigment centres on the eye chart with the fitted
mesh and turn each globe towards the local forward axis. A straight
axis can still look crossed when its pivot is off centre in the lid.
Translate the pivot and globe together towards the midpoint of the
wet margin, following the fall of the outer rim towards the temple.
The regression reads the pivots, margins and pigment centres from
the final packed triangles before adding the gaze animation. It allows
0.35 degrees of yaw, 0.4 degrees of disagreement in pitch and 0.4 mm of
lateral offset from the midpoint. These tolerances describe the sample.

For a detailed eye, the iris pigment, sclera and reflection use separate
frames of reference. Tilt the reflected light over the corneal cap
using the local UV gradient. Estimate the footprint on the smooth globe
so antialiasing needs only first derivatives. The reflected area light
is an approximation. The wet return stays on the moving lower margin.
Lash coverage is a render option and never changes the saved actor.

Fit a globe by translating it and applying the same scale on all axes.
A skin deformation at every eye vertex would stretch a round pupil when
the lids narrow. Estimate the required clearance at five locations
along the lower rim. Move the pivot and the eye together. Ease this
correction and the lid fit in as the new orbital controls leave zero so
a saved V1 actor retains its original shape.

Measure the edited vertical opening at 13 locations per eye. Scale the
upper and lower closure travel together. The lid weights at the outer
corner account for orbital width in this cook. Changing iris pigment
or the strength of the eye finish leaves those controls untouched.
The [native regression](../../Scripts/test-character-people.py)
replaces only the synthetic globe texture. The open view must change.
At full closure the portrait and eye close-up must each match their
counterpart exactly.

The cook smooths the front panel of the short-sleeved top and adds
clearance below the back of the collar and over the thighs. Apply these
adjustments before checking the existing distortion and contact limits.
For edited builds the sample eases in an outward arm swing
based on the displacement at hip height. The pose cache keys include
that clearance. The recorded replay keeps its original targets.
Check the posed garments separately from the bind-pose checks.

[Hairstyles](../../Samples/NativeWindow/CharacterHaircut.swift) reuse
the sampled head surface, original cap and ordered 17-pair strips.
Use the highest garment vertex and the eye midpoint in the same head
frame to bound the cut around the collar. Shorten the side layers
before bending them, so the ends continue to hang down. A soft curl
tapers near the temples. A rounded cut carries the volume farther
down the sides. Smooth the guide centre before building the edges
to reduce sharp changes of direction around the back of the head.
Near the crown a lock can point straight out along the surface normal.
Give it a minimum sweep along the head to avoid a reversal mid-strip.
When compression flattens a folded triangle in the lining, retain
six micrometres of the source bend, moving coincident UV seams together.
The same triangle validation still applies after fitting.
Check the input before fitting. Preserve vertex, UV and triangle counts
and the skeleton. Where a weather or performance guide is available,
rebind the two edges together. Pass the cut's leading latitude to the skin shader so the
follicle shadow follows the roots even on the lower rounded cut.
Pin the cap, roots and knot to the head
and assign a share of the existing guide motion to loose lengths.
Fit the underside of the knot to the head, tuck the shorter side of
the part and bend the long lengths over the rear collar. On the bob,
shorten the back where the ends curve inward. Let the front reach
past the cheek. A raised collar used to intersect the last segment
of the same bob on two of the three heads. Check the rear tips of
both ribbon edges against the dressed model before comparing views. These are
bounded fits for the lab wardrobe. They cannot predict every contact
under arbitrary clothing or character motion.

On the restyle cook, local subdivision can leave two half edges and
the original interior edge as a thin triangle. This happened on the
cheek and the lining under the curls. During fitting the three vertices
could become collinear. Reconnect the midpoint to the opposite corner
during the cook. Only change an interior diagonal on the same material
and UV chart when both new triangles have adequate altitude and face
their surface normals. Preserve the exterior boundary, vertex positions,
texture coordinates, weights and number of triangles. Fit brow and
lash anchors to the resulting surface. Keep standard runtime validation.

On a fitted head, recover the four anchors along each brow hair once
from the packed skin triangles. Interpolate their moved corners and
rotate each pair with the surface. Warping a hair independently could
bury the shaft between the corners of a reshaped brow. Blend in the
correction with the orbital controls. Preserve the original deformation
for earlier packs or an incomplete fit. Check all 1,920 anchors on the
six fitted packs, including the roots during a blink.

The fitted cook allows room for a turning collar. On the backward
swing of the detailed portrait, a narrow shoulder span can bring
the fingers through the trousers. Move the wrist target out before
the arm solve as the hand passes the hip. Ease in additional
clearance for wider builds when using the new body controls. Keep
the authored reach target and the original shoe constraints.

The serial renderer validates all parts before installing an edit, including
changes to skin weights. Undo restores the original influences. The lab
is limited to the documented detailed wardrobe. Inspect
extreme combinations and movement in the intended shots.

### Compatibility

Use the V2 manifest for population batches and V2 projects for extended
keys. Never reinterpret a V1 key as a new control. Retain the project
byte limit, exact source and wardrobe checks and exclusive export.
Changing the ID mapping requires a new calibration version. Keep the
manifest for reproduction and the individual project for editing.
These controls do not certify photorealism, individual recognition,
garment clearance or production character performance.

An offscreen portrait of an extended design pays for one setup draw
when its renderer is new. On the local Mac, the first sample of fine
hair could differ from later repeats by one encoded level. Replacing
the targets or restoring the pose did not recreate the difference.
Replacing the renderer did. Complete the setup draw at the requested
tick before reading any PNG. Reuse the targets and compare exported
images exactly on the same setup. This neither prepares a visible
drawable nor guarantees matching pixels across devices or OS releases.
