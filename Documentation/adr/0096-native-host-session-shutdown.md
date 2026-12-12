# ADR 0096: Stop native session admission before drain and release

## Status

Accepted for the first native-host lifecycle increment.

## Context

`EngineRuntime` owns a synchronous subsystem graph and registered references. `EngineJobSystem`
provides bounded asynchronous work with cooperative cancellation, and the generic snapshot host
limits Metal submissions to three in-flight frames. Those owners previously had independent
shutdown paths, so a host could release its runtime while jobs or command buffers still referenced
session data.

## Decision

`EngineRuntime` may own one bounded job executor. Callers submit through `submitJob` only while the
runtime is `.running`. `stopAdmission()` makes the session terminal for clock, resource, and job
admission, then cancels queued jobs and requests cancellation of active jobs. A running operation
retains its captured owners until it returns. Runtime drain includes its async completion callback,
so a runtime-bound sector stream cannot publish after drain. Sector publication and request updates
use the runtime's running-session gate. `shutdownAndDrain(timeout:)` reports completion or the count
of still-running jobs; timeout never authorizes resource release.

The generic native host uses one `NativeHostLifecycle` per window session. Shutdown closes frame
admission first, then closes runtime/job admission. It waits for committed Metal commands, drains
jobs, runs synchronous subsystem stop hooks in reverse dependency order on the lifecycle executor,
and only then releases registered references. Each wait is bounded. The host backs off its diagnostic
interval to 30 seconds while retaining the view, runtime, and renderer owner. A late frame ticket
belongs to its originating tracker and cannot free a new session's slot.

Hooks must leave lifecycle decisions to their caller. As a defensive measure, the subsystem
graph rejects nested starts and ignores nested shutdown during startup, rollback, and teardown.
If a stop hook calls runtime shutdown, the nested call reports incomplete and releases nothing.
Only the outer call may release registered references after every stop hook returns. Concurrent
native shutdown callers recheck the first completed report after each suspension so they share
the original release count while still reading current frame and job metrics.

The frame tracker holds a reservation through the command's commit attempt so shutdown cannot
release the renderer during that hand-off. A rejected commit retires the ticket as failed without
waiting for a Metal completion callback that will never run.

The generic snapshot host starts its renderer through the subsystem graph. A runtime-bound
`WorldSectorStream` submits its loads through the runtime, so cancellation and drain apply to those
loads too. A representative graph starts sector jobs, physics, then renderer; after frames and jobs
retire, teardown runs renderer, physics, sector jobs, then releases remaining runtime references.
The current snapshot window has only a renderer subsystem; synthetic host-route tests cover the
other stages until a consuming host wires them in.

Subsystem hooks remain synchronous. The host calls them on the main actor after asynchronous drain
returns. Hooks must not recursively call runtime lifecycle operations, and code running on the job
executor must not wait for shutdown of that same executor. The runtime session gate is non-reentrant:
sector validation, generic-key hashing, job cancellation and scheduling, and destruction of displaced
payloads happen outside it. Only prepared state assignments are serialized against stop-admission. The scheduler snapshots
pending and running work under its lock, then requests cancellation outside scheduler and
lifecycle locks because Swift can run caller cancellation handlers synchronously. Drain accounts
for cancellation delivery as well as running jobs; the synchronous release path checks the same
retirement boundary rather than inferring it from diagnostic counters.

## Consequences and limits

Synthetic tests cover startup rollback at each graph stage, rejection after admission closes, a
timed-out non-cooperative job and delayed completion callback, resource retention through frame and
job retirement, a rejected frame commit, reverse teardown, repeated timed waits with one retirement
observer, target generation replacement while frames are outstanding, late frame completion
isolation, stale sector load rejection, and repeated session restarts with stable frame, job, and
registered-resource counters. These checks do not establish long-duration process-footprint
stability or a visible Metal window's resize, close, and reopen behavior on physical Apple Silicon.
Non-cooperative jobs and unretired GPU work can keep a session alive indefinitely; early release
would violate ownership. Copy-on-write staging of sector state is bounded by the configured resident
set, but its cost under a representative streaming workload has not been measured.
