# ADR 0294: Separate guide contacts from visible hair density

For [#81](https://github.com/mehul0810/aegis-engine/issues/81), keep the
[rig study](../development/skinned-mesh.md#individual-strands-and-two-cloth-layers-on-the-moving-figure)
within its existing geometry and palette limits. Filter three tapered
profiles per fringe strip using the strip's own texture footprint. Keep
one authored fringe group after opaque geometry with read-only depth.
This adds no independent particles, arbitrary transparency sorting or
new material file flags. The shader library and source digests move
together. The required snapshot functions and their ABI stay unchanged.

Use opt-in [sweeps](../development/secondary-surface.md) to handle an arm
or garment pair crossing between samples. A contact follows the local
point on the limb. Projecting against the faster end of the entire arm
could pull cloth through empty space. Keep the per-candidate search
bounded and signal fallback when the final path remains inconclusive.

The [two-actor check](../development/skinned-mesh.md#change-jacket-fabric-while-two-actors-walk)
keeps pose ownership separate from the renderer generation. Only
geometry-compatible fabrics share the same simulation. Stage the next
generation under one shared skin budget before swapping. Keep the old
buffers charged until their final user retires. The serial check favors
reproducible color and depth comparisons over throughput measurements.
