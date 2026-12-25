# Authored shoreline bed and flow field (#85)

ShorelineWaterField is an optional, CPU-sampled authored bed/current
tile for the existing WaterSurface wave and buoyancy path. It does not
introduce another wave simulator, renderer, physics solver, streamed
resource manager or graphics dependency. WaterSurface's constant-depth
public path keeps its existing phase, tide, normal and velocity math;
the new field shares that evaluation and substitutes its local current
and signed bed depth.

A field contains 2–257 corners per axis and at most 16,384 nodes total,
with spacing in metres. Each node specifies signed depth below the
shared mean WaterSurface plane (negative is land above that plane)
and XZ current up to 50 m/s. The tile origin is the minimum XZ corner;
the Y component is not a separate water level. Use the same water
surface phase anchor and authored shared corner data across adjacent
tiles; different independently authored waves are not made seamless
by this API. Bilinear interpolation yields bed depth and current,
including exact maximum-edge corners. Each field only samples its
own admitted local area, rather than restricting global world size.

The query combines current with the existing material vertical velocity
expression, partial_t wave height + current dot gradient. Positive
actual depth exposes a WaterSurface.Sample whose depth and force math
match the authored bed while leaving terrain collision to the physics
owner. Zero/negative actual depth returns a valid dry Sample without a
wetSurface. Nil means an invalid or out-of-bounds query, not dry land.
A wet sample has a continuous shallow-water mask (4*t*(1-t), where t is
actual depth divided by the configured foam band, clamped to [0,1]).
This is an authored visualization control, not a wave-breaking solver.
The consumer must keep a dry result visually and physically dry and
must not reinterpret failed sampling or unloaded cells as valid water.

The field is immutable and its work is bounded: four nodes and the
existing maximum of eight waves per query. Use the same accepted time,
surface and admitted field generation for mesh/normal, foam and
buoyancy samples, independently of visual LOD. Existing WorldSectorWindow
or WorldSectorStream owns resident generations and bytes. A field
performs no asynchronous loads or GPU allocations.

Regression sources cover dry/wet/outside distinction, shallow depth,
current and Archimedes force using the existing sample, exact shared
edge with distant coordinates, same geometry and corrected material
velocity, eviction/reconstruction and malformed bounds. No tests were
executed for this draft. #85 remains open for native water rendering,
refraction/reflection fallback, actual floating-body route and streamed
collision, foam/refraction visual validation, independent pinned
consumer, resource/timing budgets and physical qualification.
