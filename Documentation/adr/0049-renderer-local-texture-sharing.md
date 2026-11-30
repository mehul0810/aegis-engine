# ADR 0049 — Share identical registered mesh textures within one renderer

Registered mesh materials can request the same texture several times.
Keep the current resource table and upload path, and make sharing optional
while comparing residency and startup behavior on representative assets.

An opt-in table shares uploads during renderer initialization. The key
includes size, pixel format, mip policy, and bytes. Dictionary equality
must compare the full key, including bytes, before reusing a resource.
The lookup lives only during setup. Each render material keeps its
texture references, and the frame path never runs matching logic.

Charge all authored maps under the existing conservative registration
budget. Report actual upload counts and logical mip bytes separately.
The Metal test compares identical rendered output with and without sharing.
The asset report supports the same workload comparison for other assets.

This keeps GPU ownership within the renderer. Reconsider the scope when
streaming needs explicit shared-resource handles, eviction, or resources
that outlive one renderer. The renderer-local counts do not substitute for
physical memory and process footprint measurements.

In the M1 Max release fixture with a repeated 2 × 2 color map, sharing
reduced two uploads to one and 32 logical mip bytes to 16. The measured
median offscreen GPU command time was about 0.061 ms in each mode.
This small match does not establish a startup or frame-time advantage.
