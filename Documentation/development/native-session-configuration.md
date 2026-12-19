# Generic native snapshot session configuration

`NativeSceneSnapshotApp.run` and `runReportingStartupFailure` accept an `EngineConfiguration`.
Existing calls keep the `.nativeLab` default. The selected value is used to create that native
session's `EngineRuntime` before renderer startup and window creation. The simple `run` entry point
continues to ignore startup failures; callers that need to recover should use
`runReportingStartupFailure` and inspect its `NativeHostStartupFailure`.

`NativeHostStartupFailure.receipt` produces a bounded schema-versioned record containing the
failure stage and, when a typed subsystem startup failed, that runtime's synchronous rollback
receipt. It never serializes the underlying error description. Subsystem identifiers are included
verbatim and must be public-safe. The receipt is local diagnostic context: returned rollback hooks
do not prove asynchronous resource cleanup, successful retry, process isolation, GPU recovery, or
recovery from a crash or hang.

## Defaults and units

`.nativeLab` uses the sample fixed-step clock and a 64-entry retained-resource limit:

| Setting | Default | Units and enforcement |
| --- | ---: | --- |
| `fixedStepClock.stepIntervalSeconds` | `1 / 60` | Seconds per fixed simulation step. |
| `fixedStepClock.maximumElapsedPerAdvance` | `0.10` | Seconds accepted from one clock advance; excess time is reported as dropped. |
| `fixedStepClock.maximumStepsPerAdvance` | `6` | Maximum fixed updates in one advance, bounding catch-up work. |
| `maximumOwnedResources` | `64` | Strongly retained resource objects registered to this session. |

`EngineConfiguration` accepts resource limits from 1 through 65,536 and no more than 256 steps per
advance. Fixed-step durations and elapsed-time caps must be finite and positive. Invalid values fail
configuration construction, before the native entry point can create a window. A session advance
also rejects a `FixedStepClock` whose configuration does not match the session.

## Session and process boundaries

Each `EngineRuntime` owns its own configuration, fixed-step policy and retained-object count, so
successive game sessions may select different values. `maximumOwnedResources` is an object-count
limit, not a byte or GPU-memory budget. These limits are not aggregated across a process, do not
reserve memory, and do not constrain resources a game keeps outside the runtime registry. AppKit's
shared `NSApplication` and the selected `MTLDevice` are not owned or budgeted per runtime; sessions
share system memory, GPU capacity and memory pressure. Byte accounting and residency budgets are
separate concerns.

This document covers the generic snapshot embedding host. It does not qualify a consuming game,
change adaptive settings during play, or promote engine capability maturity. Physical lifecycle and
performance gates remain subject to the separate hardware and review evidence recorded for those
gates.
