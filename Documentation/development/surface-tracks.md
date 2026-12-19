# Wet contact tracks

`SurfaceTrack` connects [environment samples](https://github.com/mehul0810/aegis-engine/issues/17)
to confirmed support contacts for [#192](https://github.com/mehul0810/aegis-engine/issues/192).
Use one value per moving source. Supply a stable increasing contact ID, absolute
position and receiver sector. Pass the current weather and the receiver's
exposure to ambient moisture. Zero exposure models a dry shelter floor.
Shallow water always supplies full moisture. An accepted cue provides the
same strike ID and local XZ coordinates for sound and splash placement.
A rejected strike consumes no ID or variation.

Call `advance(seconds:)` with accepted simulation time. `SurfaceTransfer`
owns pickup, deposition and fading. Each source retains at most eight marks
and eight associated world anchors. Query `marks(relativeTo:maximumAxisOffsetMeters:)`
for the current local frame. Projection skips out-of-window marks and is
independent of camera cuts. Unload the receiver before recycling its sector
ID. Unloading does not dry the moving source. Start a new value on restart
or teleport. The game owns source count, contact classification, traction
and effect submission. Skipping mark queries does not change contact state.

Run `swift test --filter SurfaceTrackTests`. The deterministic fixture requires
exact contact IDs and positions at binary-exact offsets from a 1e12 m origin,
strengths 1 and 0.75 on the first two dry steps after water, half strength
after eight seconds, and no surviving marks after another 80 seconds. Airborne
and all-dry controls must produce no marks. Replay with optional rustle off
must preserve all mark values. This verifies CPU placement data only. Visible
alignment, physical contact acquisition, GPU budgets and independent gameplay
remain unverified.

When rain and drying need history, retain one `SurfaceMoisture` per active
receiver. Set its initial value from authored conditions or restored state.
Advance with the local rain exposure and elapsed simulation time, up to
60 seconds of constant input per call. Pass the resulting value directly
to `SurfaceTrack.contact` as `localWetness`. Enclosure stops new rain and
leaves the film to dry. Camera cuts have no effect on this cell-owned state.
The headless crossing exercises separate street and shelter histories.
