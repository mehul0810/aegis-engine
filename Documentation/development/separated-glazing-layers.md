# Bounded separated glazing layers

Issue #72, opt-in extension to the generic snapshot raster renderer. Existing
opaque/masked pipelines and default no-glazing budget are unchanged.
The previous one-shell ceiling remains the default for glazing-enabled callers.

A caller can set `maximumGlazingShells` to 2...8 in the renderer budget. The
limit applies to registered shell meshes and visible shell instances. Each
shell instance uses its own existing premultiplied reflective-glazing shader
draw with depth read and no depth write; additional draws are charged before
frame-slot acquisition. Opaque draws remain first. XY sheets and shell
instances share one far-to-near list by Z distance from the camera. Conservative
sphere-projected Z intervals must not intersect one another or a sheet in
the expanded opt-in tier; shells
containing the camera, overlapping coplanar sheet bounds and exceeded budgets
are refused before encoding. Disjoint coplanar sheets preserve authored order. The original one-shell tier
retains its prior sheet/shell acceptance and sheet-only overlap behavior.
No extra texture or persistent buffer is allocated; at most 8 shells and
8 sheets participate in the bounded pairwise interval validation. Caller can
recover by selecting nonintersecting proxies or the original opaque path.

This contract assumes distinct depth slabs, not general alpha-blended triangle
sorting, closed curved shell self-compositing, physically accurate transmission,
or order-independent transparency. Rain retains its existing foreground-only
contract. Existing frame lifecycle and retained resource ownership apply.
The new readback regression covers separate shells, submission permutation,
draw budget refusal and overlap refusal; it is source only until executed.
Independent layered glass/skin/particle scenes, camera reversal, resizing,
streaming, overdraw and GPU/CPU cost across physical target tiers are open.
No capability promotion or hardware measurements are claimed.
