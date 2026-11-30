# ADR 0068: shared render-target residency budget

**Status:** accepted for the experimental generic-scene render path.

## Context

ADR 0033 gives each immutable color/depth target generation its own allocation limit and retains the set through renderer command completion. A resize creates a second generation while the old one may still be live. Multiple views can also own separate target sets. Per-generation limits alone do not bound the combined target heaps.

## Decision

Add `SceneSnapshotRenderTargetResidencyBudget` as an explicit, thread-safe counter shared by target sets whose heap residency must be bounded together. Its default limit is 256 MiB and its hard limit is 1 GiB. Callers may share one budget across views; `resized` always carries the existing budget forward. Each budget reports current and peak reserved bytes.

Before creating a Metal heap, the render graph reserves its planned heap bytes. Once the device returns the heap, it reconciles the reservation against the reported heap size and current allocation before creating any textures. It checks the reported heap accounting again before returning the generation. The target set, both public texture objects, and the heap object retain the same reservation, so keeping a texture, pass descriptor, or heap alive also keeps its heap bytes charged.

The budget counts planned and device-reported bytes for graph-owned color/depth target heaps associated with that budget. A device may round a heap after creation; that reported size is reconciled before texture creation, but the budget does not prove a strict bound on transient driver allocation or physical memory residency. It also excludes unrelated renderer resources, driver or pipeline overhead, CPU assets, and Metal objects that are not created through these target sets.

## Alternatives

- **Keep per-generation limits only:** rejected because each generation can fit separately while the combined old and new heaps exceed the intended target budget.
- **Use one hidden process-wide or per-device counter:** rejected because independent renderers and consumers need explicit ownership and predictable limits.
- **Create a full residency manager:** deferred until a second subsystem needs a broader typed resource lifecycle and byte accounting contract.

## Consequences

- Resize generations and selected multi-view target sets can share one aggregate byte cap.
- A new generation fails before texture creation when the shared allowance is exhausted; the old generation remains valid.
- The native sample records current and peak target heap bytes alongside resize allocation timing.
- The per-generation 128 MiB default remains in force; the shared 256 MiB default permits common resize overlap while bounding repeated in-flight generations.
- The reservation follows retained textures, render-pass descriptors, and heap objects through Objective-C object associations, including when callers retain those values beyond the target set.
- The counter reports planned/device-reported target-heap bytes; it is not complete CPU/GPU residency accounting or a physical memory-pressure manager, and does not guarantee a strict cap on transient driver allocation. Device-backed resize and retention validation remains required.

## Validation

Pure regressions exercise limits, concurrent-live reservation arithmetic, peak accounting, resize adjustments, and release. The GPU integration test also checks that retained textures, a pass descriptor, and a heap preserve their charge after the set is released. In this environment, the pure cases pass; Metal-backed allocation, resource-retention, readback, and visible resize tests skip because no Metal device is available.

## Reconsider when

Measure heap rounding, committed bytes and resize high-water behavior on Apple Silicon; compare the budget to process physical footprint under a visible resize route. Expand the contract only when another renderer resource class needs the same accounting.
