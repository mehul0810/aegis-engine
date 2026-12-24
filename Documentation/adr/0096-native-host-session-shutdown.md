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

Frame and job drains use separate instances of the same one-shot retirement signal.
Each accepts up to 64 concurrent timed waits. A cancelled or timed-out wait releases
its timer and slot. Excess frame callers return immediately. While retirement is
unconfirmed, the host reports `waitingForFrames` and retains resources for a retry.
Only the completion observer can confirm that all submitted work retired, including
after an individual GPU failure closed admission. This bounds waiting state without
imposing a deadline on GPU ownership.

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

## Street session retirement

The street driver now uses the same host lifecycle as the generic scene.
Closing frame admission precedes runtime cancellation. If GPU frames or jobs
are still running, the driver and its runtime remain alive while bounded drain
attempts report progress. When no work is pending, the existing synchronous
close behavior remains available. A new session owns separate submissions and
can start while the old session drains.

A callback can stop the session while a skinned frame is being encoded. A
rejected frame reservation now abandons the unsubmitted command and releases
its skin slot rather than submitting GPU work outside the lifecycle tracker.
Submitted skin slots remain reserved until their command completes.

Run `AEGIS_TEST_VISIBLE_LIFECYCLE=1 swift test --filter NativeStreetLifecycleTests/testVisibleStreetResizeCloseAndRestart`
on a logged-in Mac to exercise real visible windows. The diagnostic uses two
warmup sessions and four measured sessions, with three drawable sizes in each.
It checks GPU submissions retire and renderer owners release after closing. It
reports Metal and process memory samples without treating them as an exact
resource census or proof of sustained thermal stability.

Both modes finish with one additional window outside the measured close cycles.
It requests Quit twice through the delegate and intercepts the AppKit reply
to keep XCTest alive. Admission must close immediately and exactly one approval
must follow frame retirement within five seconds. This checks the delegate
while the window is live. It does not test process exit or prove presentation.

A visible close exposed an over-release in AppKit teardown. The street and
snapshot hosts now keep ARC ownership of the window after close and release
their strong references during session cleanup. The opt-in visible test
exercises this path with the real close callback, three sizes per session and
an explicit stop. Every measured session must retire all submitted frames
within five seconds and leave no pending frames or live renderer owner.

The extended diagnostic uses `AEGIS_TEST_VISIBLE_LIFECYCLE=180 swift test --filter NativeStreetLifecycleTests/testVisibleStreetResizeCloseAndRestart`.
After two warmups it runs twelve sessions with three five-second size phases,
requesting draws at approximately 30 Hz. Each phase needs more than 30
submissions. Each close must retire every submitted frame and leave no live
renderer. The peak post-close Metal allocation and final process footprint
must each stay within 64 MiB of their respective warm readings, a local
lifecycle regression budget allowing for drawable and allocator caches.
These are separate counters. The check does not qualify frame pacing.
