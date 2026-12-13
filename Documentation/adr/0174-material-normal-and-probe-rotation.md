# ADR 0174: Correct scaled normals and rotate diffuse probes

## Status

Experimental work toward #74. Extends [ADR 0021](0021-diffuse-image-probe.md).
These changes do not qualify image-based lighting or a production scene.

## Context

A surface normal must follow the inverse transpose of its model transform.
Applying only the object rotation gives a different light response on a sloped
surface under nonuniform scale. A diffuse image probe also needs to be aligned
with its associated environment without rebuilding the original image.

## Decision

Transform legacy street normals by inverse scale followed by instance rotation.
For tangent-space inputs, transform tangents by the forward scale and account
for handedness. The shader guards collapsed scale axes to keep the output
finite. Supported consumer transformations still follow the existing scene
interfaces and validation.

Allow callers to rotate an already projected diffuse environment around world Y.
Rotate its nine spherical-harmonic coefficients analytically. Positive angles
rotate +X toward +Z. Invalid angles are rejected. This changes diffuse lighting
only. It does not rotate a sky, specular reflection, local light or shadow. The
consumer must align all of those inputs independently.

## Evidence and remaining work

The GPU regression measures transformed normals against the inverse-transpose
reference. The probe regression compares rotated lighting with an independently
rotated evaluation direction. Run swift test, swift build -c release, shader
compilation, and the material and environment benchmarks on the same device.
These are synthetic checks. Production requires representative assets, visual
review in motion, measured frame and memory budgets, and integration in a pinned
consumer. The existing specular environment quality gates remain open.

This follows the role of [roughness, base color and metallic inputs](https://dev.epicgames.com/documentation/en-us/unreal-engine/physically-based-materials-in-unreal-engine)
and the separation of diffuse and specular approximations described in
[Filament's rendering documentation](https://google.github.io/filament/main/filament.html).
