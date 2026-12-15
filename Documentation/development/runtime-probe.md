# Public runtime integration and restart checks

Run `python3 Scripts/test-runtime-probe.py` on macOS from a committed
checkout. It reads the fixture from HEAD, creates a disposable SwiftPM
client, pins the local Git URL at that SHA, checks the resolved revision
and runs the release executable. The client digest covers each file name,
a zero separator and the binary SHA-256 of its contents in script order.
Use `--checkout` for an unpinned preflight only. Both fixtures belong to
the engine. Neither establishes independent game adoption or Level 3.

## Physics and gameplay (#143, #148)

The client steps a dynamic sphere against a stationary box. One contact
drives a gate transition before the presentation subscriber reads the new
state. A separate grant and spend sequence must retain its state while
the spend provider is absent and succeed when it returns.

Own one PhaseEvents queue per synchronous executor. Configure 1–1024
slots (element stride at most 4096 bytes) and 1–32 receivers. Keep the
subscription token to unregister. Use weak captures for owners that retain
the queue. Receivers run synchronously in physics, gameplay and presentation
order, then batch order, then registration order. A rejected batch adds
nothing. Retain mandatory inputs, flush and retry within capacity, or split
an oversized batch before admission. A pending batch blocks registration,
unsubscription and close. Recursive mutations fail. Flush before closing
to release captures. Callback work, referenced storage and client lifetimes
remain the caller's responsibility.

GameplayRules v1 takes 1–128 distinct nonzero states, a valid start and
1–256 rules with unique state/input pairs. Reject invalid indices at
construction (diagnostics use zero-based positions). Up to 32 declared
provider IDs can be toggled by the host. Input, action and provider IDs
are nonzero UInt16 values. An unknown input or unavailable provider leaves
state intact. Success changes state and returns one action ID for the game
to interpret. Closing permanently disables that value. No script loading.

Use `AEGIS_MEASURE_RULES=1 swift test -j 2 --filter PhaseEventsTests`.
Require exact callback order and count, transactional overflow and stale
token rejection. For 1000 iterations of 32 events and four subscribers,
require p99 below 1 ms and logical queue plus rule storage below 64 KiB.
The storage figures exclude heap overhead and external objects.

## Other client checks

- [Hierarchy and incremental rebuild](scene-prefabs.md) (#145, #151)
- [Timeline and cue timing](cinematic-timeline.md) (#149)
- [Caption resources and layout](caption-catalog.md) (#150)
- [In-process peers, optional service and data overlay](local-peer-session.md) (#152–154)

## Native restart soak (#178)

Run these commands from the root with an available Metal device.

```sh
swift build -c release -j 2
python3 Scripts/test-route-soak-controls.py
.build/release/aegis-demo --snapshot-route-check --offscreen
python3 Scripts/test-route-soak.py .build/release/aegis-demo
```

The monitor owns two consecutive child processes. Each repeats the
offscreen continuity route for at least 300 seconds with a half-second
pause between pairs. Require 30–600 pairs per process, two sessions per
pair, 384 timed draws per pair, successful injected startup rollback,
visual reference checks and drained reservations. The watchdog kills its
own child if a pair takes over 15 seconds. The negative control stalls a
sleeper. The subsequent normal launch checks fresh-process recovery.

Record worst per-pair p95 and p99 for CPU frame start through submission
and GPU command execution. Both p95 values must stay below 33.34 ms,
including warmup. Sample process footprint, Metal allocations and file
descriptor count after each pair. Discard four warmups for these counters
and compare medians of the first and last five remaining samples per
process. Growth limits are 64 MiB, 32 MiB and eight descriptors respectively.
Inspect the series for unexplained growth even within those limits.
Sampled maxima can miss transient peaks. Unified memory figures overlap.
This bounded restart workload does not establish visible presentation,
continuous game uptime, crash recovery, independent game stability or
performance on other hardware.
