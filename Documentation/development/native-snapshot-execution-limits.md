# Game-defined native snapshot execution limits

Implementation slice for [#100](https://github.com/mehul0810/aegis-engine/issues/100).
The generic native host already passes `EngineConfiguration` into its
session runtime; the game owns simulation clock accumulators and resource-count
limits. Previously, the host always used a one-worker, eight-queued-job
executor and three native frame-admission slots.

The optional `NativeSnapshotExecutionLimits` passed through any
`NativeSceneSnapshotApp` startup path selects the validated
`EngineJobSystemConfiguration` and a maximum of one, two or three native
in-flight/reserved frame slots. Existing callers omit it and retain the old
defaults. The game can set job queue count, estimated outstanding memory
bytes, priority reservation and other existing executor options using the
original Core configuration. Worker count cannot exceed the actual host's
active processor count. The host rechecks worker admission at runtime
construction, reporting the existing typed configuration startup failure
before renderer startup or window creation if incompatible.

The native lifecycle owns its configured admission tracker, which cannot
reserve beyond the session's declared slot count. Old tickets, closed
admission, commit failures and retirement use the existing identity and
lifetime rules. Adaptive rendering may impose a lower independent ceiling;
the effective limit is the stricter of them. These settings are
per-session ceilings, not claims of total process memory or GPU throughput.
They do not alter the renderer's immutable capacity, game-owned simulation
implementation or independently owned job systems.

Regression source exercises invalid counts, worker compatibility, two
different game-owned job and slot caps, exact memory budget admission,
foreign/stale tickets and clean lifecycle shutdown. Suggested host command:
`swift test --filter NativeSnapshotExecutionLimitsTests`.
No build/test executed for this draft. Public native startup with two
independent consumers, actual clock and renderer behavior in their visible
routes, measured startup/teardown cost and physical resource qualification
under #100 remain open. No capability promotion is made.
