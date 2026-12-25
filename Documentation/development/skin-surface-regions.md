# Public opt-in skin material regions (#79)

The existing skin diffuse response integrates a local cosine over a convex
surface/Gaussian profile; the generic snapshot and mapped skinned shader
paths already evaluate it. Previously the profile and its binding were
package-only, with one selected material in the generic renderer.
SkinSurfaceRegion exposes an explicitly authored, bounded configuration
without changing the default material model or any shader.

Supply a material handle, positive curvature radius in metres and RGB
Gaussian diffusion lengths in metres. The existing integrator rejects
nonfinite/input ratios outside 0.005...0.125 relative to radius. The
129 RGB float4 table is immutable and computed at admission. Choose
independent rights-cleared optical calibration and content; these
settings do not identify a person or establish measured tissue accuracy.

For the generic SceneSnapshotRenderer, initialize a SceneRenderMesh with
skinRegions containing one to eight distinct existing material handles.
The existing diffuse shader accepts scalar metallic-roughness textured
dielectrics (metallic zero). Unsupported/missing and duplicate material
references reject before renderer allocation. Select separate head and
hand (or other authored) response profiles on one mesh. All other
submeshes, including eyes, clothing and other surfaces, keep their
existing shading. The renderer uses the actual per-material table for
each draw and reserves its logical 2064 bytes per region in the ordinary
resource budget. Vertex-target morph interpolation remains unsupported
for this generic skin response.

For the existing StreetMeshSkin deformation path, call withSkinRegion
to select one mapped dielectric skin material, using the current
skinned diffuse shader and per-primitive texture gradients. The source
binding remains unchanged. The established StreetRenderer shadow-map
and analytic-environment restrictions still apply; this overload does
not silently disable either. The game chooses the supported path or
ordinary opaque fallback and owns its deformation/mesh lifetime.

The profile is an approximate direct diffuse spread for a convex patch,
not full subsurface transport, thickness, translucency, arbitrary
visibility, cornea or hair shading. Generic and mapped skinned paths
retain their existing texture and material restrictions. Nothing
automatically infers the optical region or authors a human asset.
A separate native appearance/LOD budget and independent artist
reference comparison are still needed.

Regression source covers public input validation, multiple accepted
regions and isolated ordinary material, aggregate logical resource
bounds, immutable skinned opt-in, and the existing renderer's distinct
skin/ordinary material pipeline creation. No tests/builds have been
executed for this draft. Actual close/far moving adult assets, optical
calibration, eyelid/eye/hair layering, face variation, physical motion
and visual comparison under indoor/outdoor lighting and measured
hardware/consumer evidence remain open. No photorealistic or maturity
claim follows.
