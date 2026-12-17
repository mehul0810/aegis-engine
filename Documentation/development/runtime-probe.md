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

## Gameplay cues and offline stereo mix (#69, #87)

The client interprets action 7 during presentation. It plays a short latch
sound over a background when the gate opens. Duplicate input has no action
and must produce silence. The fixture creates its own nonverbal signals and
keeps the mixed PCM in memory. No audio hardware is opened for playback.

Use `AudioCueMixer.Clip(monoSamples:sampleRate:)` with 1–48,000 finite
Float samples in −1…1 at 48 kHz. Bound source and decoding work in the
consumer before creating a clip. A mixer takes 1–16 voices. Pass linear
left and right gains in 0…1 to `play(_:gain:priority:)`. At capacity
a strictly higher priority replaces the oldest voice among those at
the lowest priority. Other requests return `.refused` without queuing.
`render(frames:)` sums in admission order, clamps each channel to −1…1,
and retires finished voices. Pull 1–1024 frames at a time. Invalid gains
or lengths throw before modifying voices. On unload call `stopAll()`.

The maximum mix involves 16,384 voice frames per pull, up to 3,072,000
logical bytes of active source samples and 8192 bytes of returned stereo
samples per pull. Shared clips count once per voice. These limits exclude
allocator overhead, caller-held clips and prior output. Use one synchronous
owner and keep these allocating calls off real-time audio callbacks.

Run the client above and `swift test -j 2 --filter AudioCueMixerTests`.
Require two identical 800-frame mixes, each with two active voices and
6400 logical sample bytes. A priority-3 latch must displace a priority-1
voice and preserve the priority-2 background. After 320 frames, refuse a
lower-priority request and reject a 1025-frame pull. Resume at frame 320
for the remaining 480 frames. Both channels must exactly match the source
sum at their respective gains, with peak channel difference above 0.1.
Require zero active voices and zero retained logical sample bytes at the
end. Repeating the contact must yield 800 silent frames. Unit tests cover
invalid inputs, saturation, tied priorities and teardown at the voice cap.

This check covers an engine-authored offline interaction. Device playback,
streaming, acoustics, callback latency, independent adoption and full
gameplay flows remain open.

The local release run on macOS 27.0.1 used `--checkout` on the working
tree based on `0024ec6`. The probe reported identical pulls and a silent
duplicate. The client digest was
`baef413fd8d2c8947b9ce56ac474b9258917f5d3a90eb0783bf5f6151006a40f`.
Recheck the default pinned command after committing these changes.

## Spatial contact cues (#69, #193)

Run the same release probe and
`swift test -j 2 --filter 'SpatialAudioCueTests|AudioCueMixerTests|SurfaceStepTests'`.
The [spatial mix](../adr/0216-spatial-contact-audio.md) uses game-selected
sounds. Here the client synthesizes simple test signals and assigns walk,
run, slide and land actions to four successive sphere contacts with floors.
These are scripted strikes. The client checks a support normal, contact
phase, penetration, sensor flag, body identity and dropped events. A missing
mapping falls back to stone. Timber, shallow water and a subsequent dry
floor check wetness transfer. The first strike uses soft footwear.

Require two identical replays of these four contacts. Reject each airborne
and duplicate request. Seed 19 must produce four distinct variants. Compare
the following 800-frame pulls for each accepted contact.

- With one voice, the impact must displace rustle and refuse another rustle.
  The first output frame must be nonzero and no channel may reach clipping.
- At 8 m the samples must equal one quarter of the clear 2 m samples. At
  2 m through the raycast wall they must equal one fifth. Require absolute
  sample error below 0.00001 in both channels.
- With a second voice, reject a malformed clip and pull silence before a
  valid strike. Rustle must now change the mix. Require at most 2400 active
  source bytes and zero after each completed pull.

Allow up to 10 ms of process CPU per 16 mixes in release, including client
synthesis and sample comparisons and excluding physics. Logical sample
bytes exclude temporary outputs and allocator costs. Frame zero is relative
to accepted cue playback, independent of device latency. This engine-owned
client checks neither recorded footsteps nor audible playback.

On macOS 27.0.1 with Swift 6.4, the release `--checkout` preflight based
on `8bb6bb3` passed both replays. Peak CPU time per 16 mixes was 0.132 ms.
The client digest was
`4dd910ab4b1e0ee98745c8ba3c89c3e5f7dcfc4421a6acf6c1be562657e471e7`.
Use the default command to check a committed revision separately.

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
pair, 390 timed draws per pair (192 original draws and three matched rig
controls per session), successful injected startup rollback,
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

On 2026-12-17 the local release candidate on Apple M1 Max and macOS
27.0.1 passed both processes. Each pair contained all 390 timed draws.

| Run | Seconds | Sessions | Draws | Worst pair CPU p95 ms | Worst pair GPU p95 ms | Peak sampled footprint bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 301.20 | 452 | 88,140 | 0.377 | 4.103 | 97,780,768 |
| 2 | 301.11 | 472 | 92,040 | 0.193 | 4.176 | 94,471,152 |

Both processes held eight descriptors and reported a 16 MiB increase in
median Metal allocation. Each stayed at 17,432,576 Metal bytes for its
last 100 samples. The process footprint median changed by −5,930,984 and
+606,232 bytes respectively. These sampled totals can include retained
driver allocations even when the route ledger is empty.
