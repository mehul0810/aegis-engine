# ADR 0143: Move the native renderer to Metal 4 and add spatial upscaling

**Status:** Accepted; implementation in progress. The owner requested a full main-renderer migration and MetalFX upscaling on 2026-12-06.

## Context

The native renderer currently records its main scene, post-processing, skinning, streaming, and diagnostic work with `MTLCommandQueue` and `MTLCommandBuffer`. Metal 4 is only exercised by a one-shot compute diagnostic. MetalFX spatial scaling exists as a serial offscreen comparison pass, while the temporal pilot is benchmark-only and its reveal-quality gate rejected both checked synthetic fixtures.

Metal 4 changes the renderer's resource and submission contracts. Rendering uses argument tables and explicit residency; command buffers are recorded against allocators and submitted through `MTL4CommandQueue`; completion and drawable presentation use events/signals. This is not a command-queue type replacement. Every migrated pass must preserve the existing bounds, resource lifetimes, feature behavior, and frame accounting.

## Decision

Migrate the main native render path to Metal 4. Use the Metal 4 MetalFX spatial scaler for the initial real-time upscaling path. Spatial scaling is chosen because it does not require temporal history or motion vectors; the existing temporal candidate remains an experiment and is not promoted to runtime use.

Keep the spatial upscale opt-in until the main path passes image-quality, fallback, lifecycle, memory-budget, and physical Apple Silicon checks. Unsupported devices and failed resource setup must take an explicit supported fallback or report the feature unavailable; they must never label an unscaled frame as MetalFX output.

## Implementation sequence

1. Add bounded Metal 4 spatial scaler support and verify real HDR output readback.
2. Add the Metal 4 frame submission, residency, completion, and presentation lifecycle used by the native host.
3. Migrate the native scene renderer and its post-processing/resource passes while preserving current scene and skinning behavior.
4. Add a low-resolution HDR scene target, MetalFX spatial upscale, and output resolve in the actual native frame path. Keep render/output dimensions, residency, and per-frame memory estimates explicit.
5. Update hardware capability reporting, tests, capability documentation, and the renderer audit. Compare the same scenes at native and upscaled output resolutions; measure GPU and presentation separately on Apple Silicon.

## Tradeoffs and limits

Metal 4 requires macOS 26 and device/API support. Argument-table creation, explicit residency, and event-driven slot retirement add setup and lifetime complexity. Spatial scaling may soften detail or fail to improve frame time when the post-process, memory traffic, or scene submission dominates. No temporal stability, image-quality, or performance benefit is assumed before measurements.

## Acceptance

- The normal native rendering route uses Metal 4 command submission for scene rendering and output presentation.
- The MetalFX spatial mode consumes the actual scene color produced by that route and returns the upscaled frame for display.
- Default and explicit spatial modes have bounded target allocations and correct device/texture/fallback handling.
- Existing rendering, lighting, materials, shadows, streaming, animation, and skinning behavior remains covered by tests and visible review.
- Compare native-resolution and spatially-upscaled outputs at equal display dimensions. Report image differences and Apple Silicon timings without extrapolating beyond the tested workload.
- The exact tested revision passes `swift test`, `swift build -c release`, shader checks, and relevant native sample checks.
