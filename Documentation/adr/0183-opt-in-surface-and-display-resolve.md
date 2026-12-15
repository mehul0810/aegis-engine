# ADR 0183: Share Metal surface lighting and resolve linear highlights explicitly

## Status

Proposed local experiment for #73 and #74. Existing rendering defaults,
platform floor, asset schemas and capability levels stay unchanged.

## Decision

An application can compile its own trusted Metal entry points with
`SurfaceShaderLibrary.makeLibrary(device:source:)` at renderer setup. The
application supplies up to 256 KiB of UTF-8 source, excluding NUL. Never pass
asset text, network responses or player input. A compile error propagates
before rendering. The engine compiles the shared part of `Street.metal` with
strict floating-point semantics and scopes its helpers under `aegis`. The
normal Street shader keeps its vertex functions and bindings. This avoids
maintaining a second implementation of the direct lighting equations.

Keep layout, lighting placement, weather and content on the application side.
Supply linear Rec.709 reflectance and unit vectors. Use the anisotropic lobe
only for a dry conductor with a usable tangent. The wet layer uses the
existing air-water response. The projected panel and aperture functions
assume local xy rectangles. The thin pane returns premultiplied linear color
for a one / one-minus-source-alpha blend with depth testing and no depth writes.
Applications own ordering, mirror visibility, indirect radiance and fallback.

The application can opt into `ToneMapPass(device:display:exposure:)` with
linear RGBA16Float input. A stop doubles linear radiance. The shoulder begins
at 60% of available headroom, compresses the peak channel continuously and
gradually desaturates very bright highlights. A BGRA8 sRGB target handles
the transfer function. Extended linear output requires two independent
RGBA16Float textures. Heap, buffer, view and IOSurface attachments are
rejected for this path. Resolve to intermediate storage before any separate
display conversion. The caller must obtain current headroom, select a
compatible color space, recreate targets on changes and handle failures.
Headroom above 8 is capped and rounded down to FP16 precision. When the
reading is missing, nonfinite or no greater than one, the selector requests SDR.

## Evidence and limits

`SurfaceLibraryTests` covers two incident directions, an invalid tangent,
invalid samples, aperture and pane controls, gray and warm display patches,
an overlapping placement heap and valid recovery. The extended output is an
offscreen numeric control. Display calibration, a drawable presentation
contract and exposure metering remain separate. This path does not establish
global illumination, temporal reconstruction or general transparency support.

## Finite direct lights

In the opt-in library, `aegis::diffuser_direct` evaluates a representative
unit light direction with angular broadening. Supply linear base colour,
metallic fraction, perceptual roughness, dielectric F0, unit normal, unit
view and light directions, then nonnegative radius divided by distance.
The result includes the receiver cosine. The caller supplies radiance.

For `aegis::strip_direct`, replace the last two arguments with an offset
from receiver to centre, a perpendicular half-axis, the unit emitting
normal and a radius in metres. Use receiver-relative metres throughout.
The result includes both projected cosines and softened inverse-square
attenuation. Multiply by the total on-axis intensity in linear RGB. Four
fixed Gauss–Legendre samples integrate the segment in angle space, concentrating work near
the receiver. For angular spans of 0.001 radians or less, sampling
switches to distance along the segment to avoid cancellation.
Nonfinite inputs, lengths below 0.2 mm and radii below 1 mm return black.
The game owns light placement, intensity, masking and shadow visibility.

The approximation targets opaque isotropic surfaces. Very close or very
long emitters and narrow glossy highlights can resolve individual samples.
It does not calculate occlusion or indirect transport. The
[Metal regression](../../Tests/Rendering/SurfaceLibraryTests.swift)
compares a diffuse case with a dense reference and checks orientation,
distance, dielectric response and invalid inputs. No display or frame-rate
qualification follows from the compute test.
