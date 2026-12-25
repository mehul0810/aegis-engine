# ADR 0265 — Reuse adaptive rendering policy in serial custom renderers

## Decision

For #70 and #130, expose `AdaptiveRenderingPolicy` and `NativeAdaptiveRenderSession`
for opt-in custom renderers that do not use `SceneSnapshotRenderer`. Compose the
existing `GraphicsRoute`, `AdaptiveResolution`, `AdaptiveDetail` and native hardware
query instead of introducing a second quality advisor. The existing qualified
profile and snapshot host paths retain ownership and unchanged defaults.

The game supplies an output extent and target 30–120 FPS; the native session queries
actual MetalFX capabilities and working-set/thermal headroom. Qualified temporal
profiles require scope-matched evidence and caller-confirmed ready inputs and
history handling. The serial native adapter implements only spatial reconstruction;
it never selects temporal or Metal 4 automatically. An explicitly enabled spatial
trial begins native and uses measured GPU time to admit 2/3 (or exact 3/4 if needed),
then 1/2 internal dimensions with identical output aspect. Four consecutive slow
frames permit reduction, 30 headroom samples permit recovery, five seconds between
changes, and at most 36 changes per output generation. Resizing resets policy and
stale feedback does not count. CPU/storage-only bottlenecks do not reduce image
quality. Memory/thermal pressure constrains optional detail and vetoes increases.
The caller owns interpretation of the detail tier, collision/simulation, and output.

On scaler failure or insufficient working-set headroom, use native until resize or
explicit reset. The recommendation is not free memory, a hard residency limit or
an allocation reservation. The owner must fit all transient game targets and keep
all referenced resources alive through completion; the session is serial, consumes
one completed command per selection, and refuses in-flight reuse. No installed
chip-name-based tier table, frame interpolation or display cadence change is added.

## Evidence and limits

Deterministic unit traces cover native-first, 4K exact 2/3 and 1/2, dwell, hysteresis,
pressure, unusable/stale feedback, resize, unsupported/qualified routes and failure.
Use a pinned private consumer test for actual MetalFX timing. This is an opt-in
implementation, not proof of physical display cadence, quality floors for every
game, memory residency on every hardware tier or Level 3 of #70/#130. Do not alter
the existing capability qualification or close those issues on serial GPU results.

The default GPU allocation is 85% of the target frame interval, configurable between 50% and 100%, leaving headroom for CPU/presentation work. Backwards or nonfinite clock samples cannot alter policy state.
