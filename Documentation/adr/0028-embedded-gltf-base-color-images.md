# ADR 0028: Bounded embedded glTF base-color images

**Status:** Accepted for the offline static-mesh bootstrap compiler. This does not establish a general asset pipeline.

## Context

The static glTF JSON/GLB compiler already preserves multi-material meshes and the V5 format already carries an sRGB base-color image that the native renderer can consume. Rejecting every glTF texture prevented a common original asset from reaching that existing path. A general image pipeline, external resource resolver, material extensions, and renderer sampler redesign are larger workstreams.

## Decision

Accept a base-color image only when it is PNG or JPEG data in a buffer view of the same bounded glTF buffer. Decode through Apple's ImageIO/CoreGraphics APIs, require a source format matching its declared MIME type, dimensions no greater than 256×256, and no more than 384 KiB of total decoded RGBA8 data per input. Convert to sRGB RGBA8, reject non-opaque pixels, and store the map in the existing V5 `baseColor` material field.

Accept only texture-coordinate set 0 and a sampler whose filtering and clamp-to-edge behavior match the current static-mesh shader. Retain the linear glTF `baseColorFactor` separately. JSON glTF and GLB use the same decoder and V5 serializer. External URIs, unsupported samplers, alpha modes, metallic-roughness and normal images, and all other material extensions remain rejected.

## Consequences

- An AI coding agent can compile a small, embedded base-color textured static prop through the existing release CLI without a new package dependency or hand-authored V5 map.
- Image work stays offline and its input bytes, dimensions, aggregate decoded pixels, mesh counts, and serialized output remain bounded before runtime resource creation.
- `AegisAssets` now uses Apple image decoding for this compiler. A future portable decoder or format redesign requires a separate decision and real consumer evidence.
- The sampler and opaque-material restrictions are intentionally narrower than glTF. Import success is not a claim that arbitrary glTF semantics, production art quality, or texture streaming are supported.

## Validation and reconsideration

Synthetic tests encode small original PNGs and verify exact sRGB RGBA output, JSON/GLB byte parity, format/size/alpha/sampler rejection, and aggregate decode limits. The release CLI regression exercises the same file-to-V5 route. Metal renderer readback is conditional on a physical Metal device; this environment did not expose one during this implementation. Revisit the subset after a textured production prop has been imported, packaged, rendered in the native consumer, and reviewed from close, grazing, and moving views.
