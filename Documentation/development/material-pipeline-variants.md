# Bounded material pipeline variants

`MaterialPipelineVariants` lets a renderer prepare a small set of material-specific Metal pipelines during loading. It accepts at most eight distinct, non-negative integer material keys. A failed pipeline build is recorded in `unavailable`; other keys remain usable.

The consumer keeps its ordinary pipeline and uses it whenever a variant is absent. Resolve floating-point material tags with the exact subscript lookup so fractional, non-finite, negative, or out-of-range tags fall back without rounding. Build the variant set before drawing and keep material ownership, shader constants, and fallback policy in the renderer that understands those materials.

This helper bounds and reports pipeline preparation. It does not select a rendering architecture, guarantee a visual match, or claim a performance gain. Consumers should compare the same scene, output size, and camera path against their ordinary pipeline before enabling a variant.
