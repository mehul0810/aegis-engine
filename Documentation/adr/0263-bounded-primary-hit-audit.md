# ADR 0263: Cross-check reduced-house primary hits

## Context

The house light preflight compares contribution signals across raster and
trace renderers. It cannot establish that the full-image signal pixels hit
the same surface. Depth alone is also insufficient when two surfaces fit
inside the same normalized-depth tolerance.

## Decision

Provide a package-only copy of the trace renderer's last primary-hit guide,
limited to 524,288 pixels and available only after a successful render. It
contains local position and an internal hit tag. Opaque tags use a one-based
triangle ordinal, with a separate offset for sheet crossings; the tag is not
a stable public identity. A failed render invalidates the
readback. The normal render result and public API stay unchanged.

For the reduced house, store the raster depth and audit a fixed 50-pixel grid
using the same camera and opaque scene triangles. An independent CPU query
checks the trace ordinal and position, raster depth and the separation from
other candidate triangles. It rejects near edges, coincident surfaces, and
segment endpoints. Eligible samples are separately classified as an open or
covered geometric light segment, after range, face and skin exclusions.

## Bounds and limits

The CPU oracle accepts at most 64 registered meshes, 64 instances and
32,768 triangles. Guide readback element payload is capped at 8 MiB. The audit uses a 2%
barycentric edge margin, a 2 mm tie and endpoint margin, a 1 cm trace-position
tolerance and a 1e-5 normalized raster-depth tolerance. The latter is converted
to a depth-dependent distance before checking competing triangles. A view is
insufficient unless at least one sampled segment is open and one is covered.

Depth consistency still does not prove a raster primitive ID. The 50 geometric
samples are separate from the full-image red-signal categories; different
normal maps, materials and filtering are not resolved. This is a bounded
engine-authored diagnostic, not an independently authored photographic
reference, a visibility verdict for every pixel, or a photorealism or release
qualification.

## Validation

Exercise unique and overlapping hits, misses, inside and outside edges,
near and outside segment endpoints, close unequal surfaces, deliberately
shifted ordinal and depth, invalid inputs and recovery. Compare the existing
house command twice and account for every sampled pixel and exclusion.

Two local release runs on M1 Max, macOS 27.0.1, based on revision
`c84525635a16062d96e4cc8e442eda22ca18cf9b`, produced identical reports.
Of 50 sampled pixels, the ground view had 44 depth-consistent samples,
with 40 open and 2 covered segments. Each upstairs view had 41
depth-consistent samples and 18 covered segments, but no open segment;
those views remain insufficient for an open-versus-covered comparison.
The release executable SHA-256 was
`6c91dc2777dd26756ae51b69f99d5c6df6fabe433cfba25cb9cbcddfd7ab6a3c`;
the CPU audit source SHA-256 was
`a19e70766e88030a1202d338235ea0d71bd53980ca549b0cfab0924ad7a65bf5`.
These are local offscreen observations, not a physical display or visual
qualification.
