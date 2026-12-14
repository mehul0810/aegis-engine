# Native snapshot route

Run `swift run aegis-demo --snapshot-route-check` with an unobstructed display.
Use `--snapshot-route-check --offscreen` for the same bounded checks without a window.
This diagnostic uses generated lab geometry. It does not qualify general game content.

## Origin continuity (#71)

At 60 Hz the box moves 0.125 m per tick for 32 ticks. Its identity and absolute
position survive two changes of local frame at a 1e12 m base. Each crossing
rejects a distant origin before switching. Every frame checks the floor ray
within 1 mm and compares all BGRA bytes against the unshifted frame.
Only the window mode requires a positive presentation timestamp for each tick.
Offscreen parity passed on M1 Max. The window was occluded, leaving presentation open.

## Lifecycle

Two sessions each fail after the lane and mesh hooks start, unwind in reverse,
retry, reject a second live owner and reset a half-tick remainder. Hold a
submitted frame on a Metal event and a started job on a separate gate. A 10 ms
drain must time out with the registered target retained. The host releases
the gates, waits for Metal, drains jobs within five seconds and checks zero
runtime owners. On M1 Max the first two debug offscreen setups including rollback
took 61.84 and 5.92 ms. Host shutdown took 1.76 and 1.90 ms. These are short
diagnostic samples. Crash containment and long-duration stability remain open.

## Shared residency (#4)

The required bundled lane, optional prefetch, generic renderer, overlapping
target generations and readback staging/retirement share a 64 MiB estimate
limit. At tick eight the route drops the optional 4096-byte reservation,
checks required identity and recovers the prefetch. Both debug sessions
peaked at 15,672,144 estimated bytes and ended with zero leases. This is
scripted shedding. No OS pressure delivery or physical memory claim is made.

## Bounded jobs

The session uses one worker and two pending slots. A held worker makes the
required and optional asset requests contend. A fourth submission must fail
with queueFull. Cancel the queued prefetch, then decode it on retry. Each of
32 fixed ticks submits one velocity integration and checks its absolute result
against the analytic path. Teardown requires zero queued or running jobs and
zero reserved job bytes. This does not measure throughput.
