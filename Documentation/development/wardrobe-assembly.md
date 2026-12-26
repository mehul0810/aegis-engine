# Offline wardrobe combination admission (#189)

AEGIS's existing Blender exporter can bake one named shape preset and check
paired sleeve surfaces and stitched seams before returning a V1 pack.
[Skinned mesh export](skinned-mesh.md#bake-a-named-shape-preset) explains the
supported authoring subset and associated limits.

`WardrobeAssembly.admit` extends this path to a **complete pre-baked
combination**. It does not introduce another rig format or a runtime wardrobe
editor. A consumer provides a stable combination ID, a body pack, a face
pack, one or more garment packs with distinct slots, each part's stable
ID and selected preset ID, and the correspondence authored by the artist.
The base mesh, face, garment shapes and appearance remain consumer assets.
Parts can be built with the existing exporter or another compatible pack
producer.

The admission contract:

* Validate aggregate input bytes, selected IDs and slots, and decode each
  pack through the existing bounded reader. All parts must have the exact
  shared ordered rig (not just its ID) and the same local clip keys.
* Supply one fit for every selected garment. Every triangle on that
  garment must have exactly one authored, ordered reference triangle on
  the body or face. Reject missing, duplicate or out-of-range associations
  and inconsistent shared-vertex correspondence. This conservative subset
  intentionally does not guess nearest surfaces.
* Optionally supply `layerFits`: at most 14 additional outer-to-inner
  garment fits. An outer garment can name one inner garment; the declared
  ordering must be acyclic. Each additional fit has the same full triangle
  correspondence and clearance/gap checks as a body fit and is charged to
  the same budget. Body/face coverage remains mandatory. Slot identifiers
  are not used as anatomical layer order. Non-corresponding surfaces,
  partial garment overlap and general collision are not inferred.
* Declare seam vertex pairs, including a body-to-face seam, and choose
  absolute clearance, maximum gap and seam limits in metres before
  sampling. Evaluate bind poses plus a strictly increasing list of
  clip sample times including both endpoints. A common palette and its
  original skin weights pose each component. Paired triangle orientation
  must agree; each garment corner must meet its reference-face normal
  clearance and full displacement bound; each seam must meet its gap.
* Bound selection to 16 packs, 64 sample times, 4096 seam pairs, and a
  consumer-specified aggregate pack-byte and vertex-sample budget.
  Charge posed vertices, palette joints, compared corners and seam
  endpoints at each sample. Per-pack parser limits continue to apply.
  No per-frame surface history accumulates.

The immutable admitted result contains sorted parts, opaque preset IDs,
SHA-256 of each original input pack, and the decoded assets including
their clips and skin weights. The consumer can compare repeat-build hashes
and replace its previous selection only after admission succeeds. Errors
identify a rejected part or seam and where a sampled fit failed (index
zero is the bind pose). No output file or live actor is modified by this
API. Part/preset IDs are labels; the game must ensure they refer to its
trusted catalog. This does not claim an authenticated output manifest.

The included synthetic regression sources cover independently specified
three asymmetric-width panel sets (two garment slots), deterministic hash
ordering, malformed or over-budget selection, penetration in bind and
animated poses, misaligned seam and mismatched clip/rig. They are
engineering fixtures, not anatomical measurements or production wardrobe
assets. Tests and builds not executed for this draft.

Remaining #189 qualification: cook independently authored adult body and
face geometry, garment coverage including layer-on-layer collision, seam
and surface validation beyond declared correspondence (including
unrelated triangles and intervals between samples), neutral/seated/reaching
and turning poses across two detail levels, joint landmark checks, exact
pinned consumer evidence and measured peak memory/time. No production
fitness or maturity promotion follows from this implementation alone.
