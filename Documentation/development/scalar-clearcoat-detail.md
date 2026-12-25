# Scalar clearcoat detail and substrate controls

[#97](https://github.com/mehul0810/aegis-engine/issues/97) already has
glTF scalar clearcoat factor/roughness cooking in V8 and an opaque
clearcoat approximation in the Street and snapshot renderers. Retain that
path for ordinary coated materials and automotive finishes. Do not add
clearcoat factor/roughness/normal textures until a rights-cleared reference
shows the scalar implementation cannot represent the needed finish.

`ScalarClearcoatDetail` derives validated alternate **existing**
`SceneMesh.Material` values at cook/load time from their original authored
values. A consumer can produce:

- An unchanged authored material for the close/detail reference.
- A partial scalar layer (coat strength in 0–1) and optional minimum
  coat roughness to compare a wider, less sharp highlight. This is an
  artistic approximation, not a verified match or a GPU cost improvement.
- A substrate-only variant (zero coat factor), which selects the existing
  shader's no-coat branch. It preserves base color, metallic/roughness
  maps, normal map and scale, emissive value, material handle and topology.
  If the original coat alone selected PBR shading, the resolved matte
  dielectric is explicitly retained at zero coat. Without this detail,
  a bare control built without factors can incorrectly fall into the
  legacy material family and confound the comparison.

Use `ScalarClearcoatDetail.mesh(from:selections:)` with only selected
material handles in the mesh-local table. At most the existing 16
materials are admitted, unknown/duplicate handles reject, and the existing
SceneMesh validation rechecks the resulting material/submesh partition.
Unselected or already uncoated materials are unchanged. Base texture
bytes are shared as immutable values; GPU texture sharing, replacement
admission and in-flight retirement remain with the existing renderer
resource owner. Build alternatives from the *original* mesh each time;
deriving a second reduction from an already reduced factor would
compound attenuation. This is a loader-time operation, not a per-frame
allocation policy or automatic LOD switch.

The material outputs use the same glTF authoring units (linear scalar
metallic/roughness and clearcoat intensity, sRGB base image, linear
normal/scalar maps) and go directly into existing Street/snapshot
material submission. The existing shader's untextured coat uses the mesh
normal independently from the base normal map, with its documented
roughness floor and Schlick/GGX layer. The helper neither rewrites that
equation nor adds a texture-layer representation. Freeze variant choice,
use identical geometry/light/camera samples, and compare untone-mapped
radiance as well as calibrated output. Zero coat is a lower-cost candidate
only: measure whether its early path actually improves tails before
adopting it at a distance.

Regression source covers implicit PBR substrate preservation, plain
legacy compatibility, selected material and texture preservation,
invalid selection and same existing Metal scalar-path readbacks for
explicit versus derived bare and half-coat controls. The render fixture
is a small original analytic swatch, not production vehicle art.
No tests or builds were run per the owner's draft waiver. An independent
rights-cleared vehicle moving outdoors and in a garage, measured
highlight width/energy/sparkle, map/generation costs, and physical
performance gates remain open. No new shader or maturity claim.
