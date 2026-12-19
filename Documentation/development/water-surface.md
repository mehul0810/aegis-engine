# Shared water surface samples

`AegisCore.WaterSurface` is an opt-in analytic patch for a game-defined
region. The game selects the patch, clock, elapsed simulation time and query
points. Use a single sample for both vertex placement and physical response.
Lower visual detail by reducing the mesh density while leaving the gameplay
sample unchanged. No view state or renderer dependency enters the calculation.

## Units and time

The center is the mean surface datum in absolute metres with Y up.
Half extents, flow and wave direction use world X and Z in that order.
The bed is flat, one authored depth below the datum. Points on patch edges
are included. The game chooses ownership at shared edges and supplies
matching levels, wave phases and currents where continuity is required.

Pass total accepted milliseconds to `sample(at:clock:elapsedMilliseconds:)`
using the same `EnvironmentTransition` as other environment systems. The
tide uses the existing twice-daily triangular offset. Its velocity uses
the one-sided derivative toward the next millisecond at extrema. A wave's
phase is measured at the patch center at elapsed time zero. Period is
measured at a stationary observer, independent of day wrap.

For each wave the height contribution is `A sin(k · x + phase − ωt)`.
The horizontal gradient of the combined height defines the unit normal.
Surface velocity has the authored current as its horizontal components.
Vertical speed is the time derivative of height plus the current dotted
with its gradient. This ensures that a point moving with the surface
tracks the same elevation used for its normal. Authored waves are
kinematic. They need no simulation history or warmup.

## Force and safety contract

Query at the center of a small upright box. `Sample.forceNewtons` integrates
a uniform water column across its footprint, clamps the displaced volume
to the box volume and uses gravity of 9.81 m/s². Linear drag is the
displaced mass times the relative surface velocity times the authored
coefficient in inverse seconds. Apply the returned force once, alongside
separate body gravity. The simulation owner controls mass, time step,
integration stability and contacts. A dry box receives zero force.
Bed penetration or invalid parameters return nil. The model assumes a
locally flat surface over the box and produces no torque.

- Half extents span 0.01–65,536 m per axis per patch. Depth spans
  0.01–12,000 m and must exceed tide amplitude plus all wave amplitudes.
  Flow magnitude is capped at 50 m/s and tide amplitude at 100 m.
- A sample evaluates up to eight waves. Each permits a 0.25–10,000 m
  wavelength, 0–20 m amplitude and 250–120,000 ms period. Combined
  maximum slope is bounded by one. The caller budgets active patches,
  bodies and sample count. No grid or per-query history is allocated.
- Invalid coordinates, out-of-patch queries and vertical precision loss
  exceeding 1 mm return nil. Compute local render coordinates from the
  returned position using the game's current frame. Rebasing does not
  move the patch center.
- Each box dimension spans 0.01–10 m. Body speed is capped at 200 m/s,
  density at 1–2,000 kg/m³ and drag at 0–20 per second.

Run `swift test --filter WaterSurfaceTests` for finite-difference checks,
tide wrap, rebasing, invalid inputs and a 500 kg unit cube settling within
1 mm and 1 mm/s after 600 fixed steps. This is a numerical fixture.
Shorelines, wakes, body displacement of water, refraction, reflection,
foam, Jolt integration, visible mesh parity and independent hardware
qualification remain open under [#85](https://github.com/mehul0810/aegis-engine/issues/85).
