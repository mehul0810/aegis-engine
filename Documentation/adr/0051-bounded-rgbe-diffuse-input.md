# ADR 0051 — Load bounded RGBE input for diffuse image lighting

The existing diffuse probe takes decoded linear RGB. Add a small data
loader in AegisAssets and connect it to the native lab's opt-in probe
path. This provides an authored input path while the specular prefilter
quality gate remains open.

`RadianceEnvironmentImage.readLinearSRGB` supports a 2:1 equirectangular
RGBE file with modern separated-component run-length encoding, a
`#?RADIANCE` header, `FORMAT=32-bit_rle_rgbe`, and `-Y ... +X ...`
orientation. The supported size is 8 × 4 through 512 × 256. Bound the
file, header, scanline dimensions, literal lengths, runs and output
before copying. Use the Radiance mantissa midpoint and shared exponent.
See the [Radiance format specification](https://radsite.lbl.gov/radiance/refer/filefmts.pdf).

The caller explicitly supplies an image authored in linear sRGB primaries.
RGBE is a numeric encoding and an untagged Radiance file can use different
primaries. A supplied primaries tag must match sRGB. The loader rejects
non-unit exposure, gamma or color correction, unsupported orientation,
old scanline encodings and other unsupported metadata. It does not
apply an implicit color conversion or normalize bright values.
The existing diffuse probe independently requires each channel in 0…32.

    swift run -c release aegis-demo --diffuse-linear-srgb-hdr "/path/to/probe.hdr"

The native lab forwards the decoded probe to the existing PBR paths. The
analytic environment flag is mutually exclusive. The loader returns
linear texels, and the renderer retains only the diffuse coefficients.
On the M1 Max a native-path Metal readback from synthetic RGBE bytes
matched an independently constructed linear probe byte for byte.
The RGBE source path does not add specular IBL, general HDR import,
probe blending or production scene acceptance.

The background native file probe completed 307 GPU commands while the
window was occluded. All presentation callbacks had zero timestamps.
The path has offscreen image evidence and awaits visible validation.
