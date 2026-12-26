# Bounded deterministic lane advancement (#83)

The source-compatible stepLane wrapper now delegates to the checked,
transactional stepLaneChecked path. It accepts at most 4,096 unique actors
of one lane, with nonoverlapping 4.5 m center spacing, finite lane-local
coordinates, speed 0–200 m/s, desired speed 0.1–200 m/s and steps up to
one second. Invalid input leaves the caller roster unchanged. A zero step
preserves ordering. A successful step stages the sorted previous roster,
uses its observations for IDM, and limits new positions by the updated
leading vehicle and authored red stop coordinate. The front-to-back clamp
prevents finite-step overlap/overshoot without pretending to be a native
collision solver; callers must use the existing junction/physics owner
for traffic conflicts, collisions and steering. Input order does not
affect output. Nonrepresentable spacing is refused.

Signal durations and total cycle must be finite, and advancement reduces
a large accepted duration before the phase addition. Regression sources
cover stop-line/lead constraints, reversed order, malformed roster,
invalid durations and signal wrapping. Tests and native qualification
remain deferred.
