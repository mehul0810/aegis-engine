# Vehicle sound control (issue #194)

VehicleAudio is an opt-in AegisCore control plan for a single vehicle.
It contains metadata (stable source IDs, linear gains, intrinsic pitch
ratios and a cabin filter cutoff), not recordings or a loop player.
It does not change the existing vehicle physics or default audio path.

## Source and telemetry ownership

A player/game consumer supplies recordings and a validated catalog of two
engine loops (loaded/coasting) and at most four materials with dry/wet
rolling/slip loops per material. All nonnil loop IDs must be unique and
nonzero within a vehicle. Missing IDs are silent; missing surface IDs use
the explicitly configured fallback material. The catalog is sorted by
stable surface ID, not discovery order, and yields at most 18 source slots.

On an accepted vehicle tick, a consumer can map VehicleController.wheels
in their stable order into up to four VehicleAudio.Contact entries using
the committed contact's normal load and signed longitudinal/lateral slips,
plus the local surface identity and wetness from its surface/physics
snapshot. Omit airborne wheels; zero-load contacts do not contribute.
Use the same contact data used for traction. Ground speed comes from the
accepted chassis motion. Engine RPM and positive drive load must come
from the game's drivetrain or an explicit authored model; wheel rotation
and the ground speed alone do not establish RPM or load. The core control
plan consumes those explicit values and does not infer them from friction.

## Controls

- Loaded and coasting layers split the authored running-engine gain by
  positive drive load. Engine speed/reference RPM determines their
  intrinsic pitch. Engine-off sets both targets to zero.
- Divide wheel load by the greater of total measured load and authored
  reference total load, so four supporting wheels never multiply the
  full road gain. Scale rolling by ground speed/reference speed. Scale
  slip by the combined magnitude of signed longitudinal and lateral
  slip/reference slip speed, separately from rolling speed. Local wetness
  partitions each wheel's rolling/slip allocation between material loops.
- Blend cabin transmission and cutoff by listener placement and opening
  fraction. These are authored controls, not measured vehicle acoustics.
  They transition continuously on the accepted simulation timeline, as
  do the layer gains and intrinsic pitch. A first sample/cut snaps; an
  invalid sample leaves the controller unchanged. Zero elapsed holds the
  continuous history.
- LayerControl.spatial(...) reuses SpatialAudioCue for optional
  external positional gain and one Doppler adjustment. Use the returned
  playback rate on the original source; do not multiply intrinsic pitch
  again. Apply requested cabin cutoff in a backend that supports it.
  Avoid applying the cabin attenuation a second time as obstruction.

A pressure grant limits the number of positive layer gains. If a grant
is insufficient, retain the strongest smoothed controls with source-ID
tie-breaking and silence the rest. The plan returns stable entries even
when silent, permitting an owner to update existing loops rather than
restart them every tick. A -100 dB gain floor avoids reserving a layer
forever for an asymptotic fade. Hard grants can cause abrupt layer cuts;
the backend can crossfade only within its actual voice/residency budget.
Zero granted layers explicitly silences the vehicle. The consumer must
release native nodes, buffers and pending loads on despawn. It owns the
global vehicle/voice scheduler and stable loop residency; this value
uses bounded contact and source storage and independent per-vehicle work.
Do not use the reference short-clip mixer as a continuous loop player.

## Evidence boundaries

Regression source covers same-speed loaded/coasting, shifts, stationary
idle, off/airborne controls, load weighting, independent wet/slip roles,
cabin/window/reversal controls, invalid data, missing recordings,
deterministic grants and intrinsic/spatial pitch. A cross-module test
maps real committed VehicleController contact telemetry and chassis
motion into the control plan; its engine values are authored numeric
controls. These tests were not executed for this draft.

Issue #194 remains open for a pinned independent game and backend:
measure actual loop seam continuity, spatial roadside/cabin transitions,
recorded control/output correspondence, rollback/recovery, global
voice capacity, loading and teardown under pressure. Freeze callback,
CPU and resident-byte budgets and verify physical listening and output.
No native playback performance or production acoustic claim follows.
