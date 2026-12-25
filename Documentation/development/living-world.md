# Headless district crossing

Use a disposable parent directory. Recording requires a new child directory.
Restore reads only the selected checkpoint. Neither command opens a window.

```sh
swift build -c release
demo="$(swift build -c release --show-bin-path)/aegis-demo"
work="$(mktemp -d)"
"$demo" --living-world-check --record "$work/page"
"$demo" --living-world-check --restore "$work/page"
```

The synthetic route loads three predicted and required sectors in one
synchronous window. A rain interruption sends an actor across a junction
to shelter. A vehicle holds the crossing until tick 3. The reversed run checkpoints the junction on tick 2 with the
vehicle inside and walker waiting. It restores into a fresh controller
and rejects the previous permit before continuing on tick 3. This is an
in-memory restart. The [crossing probe](intersection.md#release-probe)
uses separate processes. A local avoidance query checks that the direct velocity is unsafe while the vehicle occupies
the crossing. The permit controls movement. Two contacts transfer moisture
to the dry floor. The regular routine resumes after arrival.

Acceptance requires the same 24 action, crossing and position observations
over eight ticks with reversed spawn order. On restart, the fixture runs
again to establish a reference. The saved page must match that reference.
Two same-tick events applied in separate batches must match a continuously
advanced page. A third event moves the actor back into sector 2 after reload.
`Scripts/test-demo-arguments.py` also checks refusal to overwrite, failed
restore after truncation and recovery from the original bytes.

Before the rain, the walker hears a request from contact 4. A stronger
occluded stimulus from 5 must never enter memory. The page at tick 8 stores
the observation, contact location and pending return step together. After
restart the walker must choose the same route at tick 9 without new stimuli.
Removing the request from consideration must instead leave the walker idle.
The six-cell route allows six search expansions, two observations and two
stimuli per decision. Only two roster members can be active.

At tick 11, check the walker and contact share a sector and that the walker
reached the requested cell. A departed contact must receive nothing. Otherwise
the fourth event updates the contact's scalar once at tick 12, including
after duplicate delivery attempts. The original observation has expired by
then. An earlier V2 district retains its three events and has no social effect.
This example owns the meaning of the contact ID and scalar. It does not
measure crowd decision latency or model a conversation.

The route uses [sector planning](sector-planning.md), [population](population.md),
[intersection control](intersection.md), [surface tracks](surface-tracks.md)
and [world pages](world-state.md). It measures neither visible play nor
real traffic dynamics. The playback fixture and all actor rules live in the
sample. Real game routes, physical frame delivery, large crowds, hardware
pressure and production qualification remain separate gates.

Each confirmed strike enters a one-event `PhaseEvents` queue. Gameplay
records its ID before presentation admits a spatial cue, despite reversed
subscription order. A four-frame offline PCM check requires right-only
output and complete retirement on each step. Both spawn orders must
deliver strikes 3 through 7 exactly once. This is a synthetic impulse
check. It does not open an audio device or assess sound quality.

The fixture extracts compact portal summaries before admitting sectors.
Before the crossing, a thin wall on the west face of sector 2 must block
discovery from sector 1 even with both cell centres clear. The open
generation must restore the five-expansion route across three sectors.
Both directions use [checked crossings](sector-planning.md#checked-crossings-between-adjacent-floors-at-the-same-height).

After the saved events resume, the walker plans from 2 to unloaded sector
4 using three summaries. The first leg enters sector 3 with only sectors
1–3 resident. The window shifts to 2–4. A mismatched payload must leave
sectors 2 and 3 available and the next leg unavailable. Retry must load
only 4. After one step inside sector 3, the check evicts 4 again. The
cached crossing must refuse movement without calling the transfer handler.
Reloading the same generation lets the walker cross with zero new search
expansions. Each leg uses at most two expansions. A planar vehicle waits
three ticks for the pedestrian to clear the junction. Each 2 m deep sector
has a walking row at z = 0.5 m and a cart lane at z = 1.25 m. The junction
conservatively reserves both paths together between x = 4 and 6 m.

The 1.6 × 0.7 m cart starts at x = 2.9 m and accelerates 0.4 s after admission.
At x = 6.3 m the center has changed sectors but the rear is at 5.5 m.
The returning pedestrian must wait one tick. The cart holds speed
for 0.5 s then brakes for 0.5 s to stop at x = 7 m. Both center checks
require less than 1 mm error and final speed below 1 mm/s. Only then can
the pedestrian take the westbound permit, exactly once, and release it
after the entire 0.5 m square footprint returns to sector 2. Only sector
1 reloads on the reverse shift. These are direct assertions after the original 24
checkpoints. They exercise neither Jolt wheel contacts nor rendered traffic.

### Replanning from observations

Use [NPCActionPlanner](../../Sources/Core/NPCActionPlanner.swift) with a
game-defined goal and a bit for each positive fact. A missing bit is unknown.
The sample plans approach and inspection from the remembered call. After
arrival, direct inspection supplies either presence or absence. The same
resolution goal then selects a reply or dismissal. In the departure case
the sample clears its sole stale observation and a repeated attempt stays
inert. The saved page contains neither a predicted outcome nor a search queue.

The sample admits four actions and eight states per search. The public
limits are 32 unit-cost actions and 256 states including the start, at most
8,192 action checks per call. Stable action IDs break equal-length ties.
An empty plan means success. Exhaustion returns no partial plan and says
nothing about reachability. Retrying with unchanged inputs and limits makes
no progress. The caller budgets searches across actors, validates effects
and replans from current observations. The planner keeps no durable cursor
or relationships. The [world page](world-state.md) owns those records.
Population-scale scheduling remains unqualified.

### Sharing navigation work

[NPCDecisionBatch](../../Sources/Core/NPCDecisionBatch.swift) advances a
game-selected group of up to 64 active minds. Use a compact dictionary
with capacity at most 256. Rebuild a sparse group outside the tick before
retrying. This bounds iteration and rollback storage. Give one serial owner the batch
and the ID-to-mind dictionary. Keep both for the next tick. Remove a mind
when its actor leaves and never recycle an old mind for a new identity. Stage
roster changes with the group if both must commit together. The batch holds
only a tick and a service cursor. World pages store knowledge. Restoring knowledge alone
starts fresh navigation searches. To resume an active tick exactly, persist
[batch progress](#active-search-restart) separately in the same transaction.

When movement can be refused, pass an `applying` closure to
`NPCDecisionBatch.advance`. It receives the staged report once, after all
actors have been evaluated. Validate the complete input set, then perform
the [shared physics step](../adr/0237-shared-character-tick.md) as the final
throwing operation. A throw preserves the batch tick, service cursor, memories
and route searches. Keep the same input pending on a pre-movement refusal.
The closure cannot roll back an external side effect. Discard failed physics
worlds and restore consistent state before continuing. See the
[room integration](../../Samples/NativeWindow/RoomDecisions.swift).

Use the game's relevance selection before submission. Each submitted mind
still senses up to 64 stimuli and scores at most 32 memories, including
while deferred. Supply bounded, side-effect-free input, visibility and
utility callbacks. Cap each group at 64 searches and 4,096 total grid
expansions per tick or choose smaller limits. Divide those budgets across
groups if they share a frame limit. Iterate returned decisions by sorted ID
when applying ordered effects. The report counts actual searches and
expansions. A cached route spends neither. A search at its destination still
costs a search slot. Zero in either budget permits sensing and cache reuse
but no new search. Rejection rolls back the group and allows same-tick retry.

Use `NPCDecisionBatch(precheckReachability: true)` to reject disconnected
goals before scheduling a search, as in the room. When no positively
scored observation shares the observer's connected region on a loaded
grid, a chosen target stays in memory and returns `.unreachable` even
with zero budget. This costs no search slot and leaves the cursor alone.
An absent grid still yields `.unavailable` for a chosen target.
Keep the same mode throughout replay. The default initializer preserves
the prior search order and timing of deferred results.

Search starts after the last served stable ID and wraps. With stable
membership and both budgets positive, a continuously requesting actor gets
service within one rotation. This bounds waiting for service, not arrival
time. Changing the grid revision or start can discard a frontier. The
64-actor regression requires everyone to finish a three-expansion route in
192 ticks at one expansion per tick.

The crossing admits one search and one expansion per tick. The walker
starts first. The driver's remembered exit must become reachable on tick 2
before clearance on tick 3. Shelter suspends navigation without erasing the
call. The driver leaves physical simulation after tick 2. A separate
world page suspends its decisions. After tick 8 the driver must replan
from the original observation on tick 9 without another sighting or
re-entering the crossing. The driver's page is a live check only. No
scheduler state is needed at the
tick 8 checkpoint because the walker is alone and has no active search.

### Active search restart

At a successfully committed tick, capture `batch.progress(actors:)` before
changing membership. Persist the sorted actor IDs, grid revisions, local
start and goal cells, optional expansion counts, scheduling mode, cursor
and tick with the corresponding knowledge and game configuration. The last
served ID can outlive a roster change. Keep the save format and integrity
checks in the consumer. Verify identity, content and coordinates before
restoration. A checksum alone cannot authenticate a save.

Restore knowledge through that exact tick with the original sensing settings.
Use `NPCDecisionBatch(resuming:actors:maximumExpansions:grid:)` off the frame
loop with the same grids. It reconstructs routes using deterministic neighbor
order and rejects a mismatched revision, impossible search or insufficient
work budget without publishing any actors. The cap is 64 actors times
4,096 expansions each. Choose a smaller limit for the actual workload.
If time, topology or local coordinates changed, deliberately resume knowledge
and replan under the new conditions. Do not carry over a path to an unseen
or changed world. See [ADR 0238](../adr/0238-npc-decision-commit.md).

#### Navigation record v1

Use `AegisAssets.NPCDecisionCheckpoint.encode(progress, contentID:)` for
a bounded subrecord in the game's `WorldStateGroup.simulation` payload.
Use `NPCDecisionCheckpoint.decode(_:contentID:tick:)` with the expected
game content ID and completed page tick. Supply a stable content ID covering
coordinate spaces, grid identities, sensing settings and rules. Change it
when any of these become incompatible. Validate the roster against page
ownership and the game's cursor and policy constraints before resuming.
The decoder checks structure and identity. Only the Core resume step
checks the grid and reconstructs work. Unknown records fail closed.

All numbers are unsigned big-endian. The 48-byte header starts with
`AEGNPC01`, followed by five 64-bit words for content ID, tick, actor
count (0–64), flags and last served ID. Bit 0 enables reachability checks.
Bit 1 marks a present cursor, including ID zero. All other bits and the
unused cursor must be zero. Each 32-byte row holds a 64-bit actor ID
in ascending order, a 64-bit grid revision, four 16-bit coordinates
(start X/Y and goal X/Y) and a 64-bit search state. Zero means absent
and requires zero revision and coordinates. One means completed. Larger
values encode pending expansions plus one. The whole record fits 2,096
bytes and counts toward the existing 64 KiB group payload bound.
No world page or group format changes.

### Matched search probe

After the release build above, run from the repository root on macOS.
This probe needs the SwiftPM layout with the AegisCore module and
`libAegisCore.a` and `libAegisAssets.a` in the release binary directory.

```sh
work="$(mktemp -d)" &&
bin="$(swift build -c release --show-bin-path)" &&
swiftc -O -swift-version 6 -I "$bin" -L "$bin" -lAegisAssets -lAegisCore \
  Benchmarks/Simulation/NPCSearch.swift -o "$work/npc-search" &&
/usr/bin/time -l "$work/npc-search"
```

One warmup pair precedes ten alternating pairs. Columns are pair, mode,
p50, p95, p99 and maximum nanoseconds per 64-actor tick. Both modes must
observe every tick and finish the same 15-edge paths on ticks 193 through
256. Each tick permits one search of up to four expansions. Direct calls
use a precomputed service order. Shared calls must discover the same order
and report the actual work. Timings cover decisions and table publication,
excluding the result comparison. For this local diagnostic manually check each
trial p95 below 10 ms and the whole probe below 64 MiB peak RSS. These
limits catch gross regressions. They do not establish frame headroom,
scene-scale pathfinding capacity or a production hardware profile.

Use the same executable to compare an uninterrupted run and a fresh process.

```sh
/usr/bin/time -l "$work/npc-search" --record "$work/slot" &&
/usr/bin/time -l "$work/npc-search" --restore "$work/slot"
```

Recording requires a new directory. The fixture supplies one visible cue
at tick 1 and saves eight world pages with a navigation record
at tick 211. Both processes check every decision against the same expected
schedule through tick 257. Nineteen actors already have routes, 45 have
spent 12 expansions each. Rebuilding must fit 825 expansions and 50 ms
including storage. Check the same 10 ms p95 tick and 64 MiB peak RSS
limits. The probe also reads its original 66-byte simulation payload for
that exact lane and tick. Only new saves use the public record. This is
a synthetic local diagnostic for one grid and one cue. The mixed-grid
test in [NPCDecisionCheckpointTests](../../Tests/Unit/NPCDecisionCheckpointTests.swift)
also checks a completed route, an idle actor and a partial search together.

Run `/usr/bin/time -l "$work/npc-search" --disconnected` for a second
paired workload under the same limits. Give 64 actors one audible cue,
one shared search and 16 expansions per tick. The first 63 lanes have a
blocked intermediate cell until tick 65. The clear lane must receive a
path on tick 1 with the precheck and tick 64 with default search.
The remaining actors must recover from memory on ticks 65 through 127
in both modes, with no search on tick 128. This measures tick latency
and waiting for a route, not physics or time to reach the destination.

### Rotating active population

Run `/usr/bin/time -l "$work/npc-search" --rotate` with the same release
probe. Eight pages each alternate seven active minds with seven dormant
ones every eight ticks. The probe checks 448 ticks in each page order.
Every actor begins with one distinct observation. A stronger occluded
cue must never replace it. Each tick allows eight searches and 120 total
expansions. All 56 active actors must have routes by the seventh tick of
each interval. Every one of the 112 IDs must finish 28 intervals.
Compare exact route readiness by ID at every tick in both runs.

Timing includes page catch-up, [decision exchange](population.md#active-decisions-and-dormant-observations)
and batch evaluation. It excludes the comparison. Require p95 below 10 ms
and process peak RSS below 64 MiB. These are diagnostic limits for fixed
lanes and a scripted relevance schedule. They exclude physical movement,
rendering, mixed-density streets and independent game qualification.

### Interrupted and completed saves

The standard record above captures the walker after accepting a call and
before resuming the approach. The actor starts step 1 on hearing the call,
then advances to step 2 when replanning after shelter. Departure cancels
the task. A confirmed contact commits a relationship and queues a reply
in one staged page. The reply is delivered at tick 12.

To exercise a fresh process after delivery, use the same demo and disposable
parent from the first example.

```sh
"$demo" --living-world-check --record-resolved "$work/resolved" &&
"$demo" --living-world-check --restore "$work/resolved"
```

The resolved page must match continuous execution. At tick 13, the actor
hears two fresh calls. Prior cooperation gives contact 4 priority. Clearing
only that relationship on a copy must select contact 6. The numeric rule
belongs to this sample. Earlier V3 saves retain their original response
without introducing a relationship. V2 has no call. Restore is read-only.

### Two-region crossing

Use the release demo and fresh disposable parent from the first example.

```sh
"$demo" --living-world-check --record-transfer "$work/crossing" &&
"$demo" --living-world-check --restore-transfer "$work/crossing"
```

The group covers sectors 1–3 in one region and sector 4 in another.
At the actual outbound crossing, recording writes the pre-transfer and
post-transfer generations. Restore checks the loaded group against the
deterministic route. If the newest generation is truncated, restore must
replay the handoff from the previous generation in memory and report
`after fallback`. Restore never writes a repair. A complete generation
retains one walker, its task, prior cooperation, observation timestamps and
a remapped future event. The existing resident event executes first. The
walker finishes its task, returns to its original owner and retains the
updated relationship. The outbound modes do not save the return.

### Return checkpoint and interrupted publication

Use fresh disposable directories. Both writing modes refuse existing paths.

```sh
"$demo" --living-world-check --record-return "$work/home" &&
"$demo" --living-world-check --restore-return "$work/home"
```

Recording submits two [regional saves](world-state.md#scheduled-regional-saves)
to one worker. Before awaiting the second result, the caller advances a
private candidate. It requires the same continuation from the reloaded group
and checks that shutdown releases the job reservation. The interruption
control uses direct publication to stop at the exact pre-rename boundary.

The first generation captures both regions at the return crossing with
the walker still visiting. The second transfers the walker and remaps
its future event behind a resident event at the same due tick. Restore
checks the entire group against the replay, then advances the loaded
state one event at a time. The resident value changes from 1 to 2 before
the walker value changes from 7 to 9. Repeating that tick delivers nothing.

To stop the disposable writer after file synchronization and before rename,
run the following separately. The first command must exit with status 73.

```sh
writer_exit=0
"$demo" --living-world-check --interrupt-return "$work/interrupted" || writer_exit=$?
test "$writer_exit" -eq 73 &&
"$demo" --living-world-check --restore-return "$work/interrupted"
```

Read-only restore ignores the pending file and replays the return from the
committed generation. Expect `after return fallback, 2 ordered return events`.
Truncating the newest committed generation gives the same fallback.
An intact outbound group fails the return check. Only the region state is
persisted here. The route and crossing tick are reconstructed by replay.
This process-exit test does not establish power-loss or disk-full recovery.

## Headless district simulation

Run from the repository root with SwiftPM and a new disposable directory.

```sh
swift build -c release -j 2
demo="$(swift build -c release --show-bin-path)/aegis-demo"
work="$(mktemp -d)"
"$demo" --living-world-check --district
"$demo" --living-world-check --district --record "$work/block"
"$demo" --living-world-check --district --restore "$work/block"
python3 Scripts/test-demo-arguments.py "$demo" -k district
```

[DistrictSimulation](../../Samples/NativeWindow/DistrictSimulation.swift) owns the synthetic rules.
[DistrictCheck](../../Samples/NativeWindow/DistrictCheck.swift) compares a storm, reversed inputs,
a dry control and a storm with witnesses starting away from the road. The three individually
simulated residents are a sample of the aggregate population. The cars, response unit and herd
use discrete locations. One tick represents one hour. Each 24-hour cycle represents one season.

| Priority | Behavior | Observable consequence |
| --- | --- | --- |
| P0 | Persistent lives | A witness remembers the incident. A companion learns of it and retains trust after reload. |
| P0 | Dormant simulation | A supplier page advances only at delivery time, consuming one event per visit. |
| P0 | Relevance | Near, regional and distant observation intervals are 1, 3 and 8 ticks. Residents queued at tick start get immediate detail. |
| P0 | Traffic | Two vehicles share an exclusive crossing with pedestrians. Wet occupancy takes longer. |
| P0 | Pedestrians | Companions seek cover together but queue and clear the crossing individually. |
| P0 | Event propagation | Only a witness reports damage. One nearby companion learns it through conversation. |
| P1 | Routines | Home, market and forest schedules resume after shelter or utility interruptions. |
| P1 | Environment | Rain drives shelter and wildlife movement. Wetness delays clearing a lane. |
| P1 | Physical changes | A damaged barrier interrupts power beyond the initial incident. Repairs persist. |
| P1 | Navigation | A road closure redirects a car through the bypass. Reopening restores the shorter path. |
| P1 | Social behavior | Trust changes the companion's route. A distant third resident stays uninformed. |
| P1 | Economy | Stock, demand and rotating buyer grants determine purchases and income. |
| P1 | Emergency response | A report sends one crew from the forest around the closure to clear the junction. |
| P1 | Wildlife | The herd seeks water, consumes seasonal forage, retreats from people and changes size. |
| P1 | Interiors | Utility availability and business hours gate market attendance. Occupancy and daylight control lighting state. |
| P2 | Seasons | Daylight, summer water demand and forage growth vary across four compressed seasons. |
| P2 | Infrastructure | A powered pump serves households before the market. Peak demand can exhaust it even with power. |
| P2 | Demographics | Construction attracts households and workers, increasing utility demand. |
| P2 | World evolution | Income funds building and upkeep. The isolated control accumulates deterioration. |
| P2 | Coupled consequences | Removing witnesses prevents dispatch. The resulting outage suppresses sales, repairs and growth. |

The fixed route accepts only exact reference checkpoints at ticks 2 and 3. It exercises
an interrupted publication, restores the junction's active and waiting rosters and compares
every subsequent state through tick 96. The Python test additionally checks refusal to
overwrite, semantic tampering, truncation, fallback and recovery across fresh processes.
The reference oracle is specific to this fixture. It is unsuitable as general save validation.

The graph has six sites. Only the home–junction link uses signal permits. The other links
model connectivity without collision geometry. The pump, wildlife, shop lighting and
construction are simulation values. There is no visual, audio, continuous physics, crowd
scale, hardware performance or independent consumer qualification in this check.

## Headless population scale

Build the release demo, then run the paired benchmark in fresh processes on an
otherwise idle machine. No window, GPU or display callback is required.

```sh
swift build -c release -j 2
demo="$(swift build -c release --show-bin-path)/aegis-demo"
python3 Scripts/test-population-scale.py "$demo"
```

Use `--living-world-check --population` for the indexed run and append
`--scan` for the full-scan reference. The reference tests eligibility on
every slot. The candidate enumerates only due slots with PopulationCadence.
Both run the same actions and maintain the same stable IDs. Three pairs run
in scan/indexed, indexed/scan and scan/indexed order. All six must agree on
the final digest. Preserve failed samples. Timing is local evidence only.

| Band | Count | Work |
| --- | ---: | --- |
| Nearby, included in active | 50 | Per-tick stimulus, memory, grid path, local avoidance, Jolt movement and two-joint clip sampling |
| Other active | 450 | Per-tick routine and movement on a 32-block commuter loop, roster changes on cell boundaries |
| Background | 10,000 | Each slot due once per 60 ticks, with periodic event catch-up |
| Regional | 100,000 | Each slot due once per 600 ticks, with periodic event catch-up |
| Vehicles, additional | 100 | Per-tick planar motion, braking, lane signals and avoidance |

The 50 nearby people are pinned in four physically separate plazas of 13,
13, 12 and 12 capsules. This respects the existing maximum of 16 per world.
The ten vehicle lanes are separate from the plazas. There is no shared
vehicle/pedestrian collision scene or behavioral claim for a city of 100,000
fully active actors. Nearby actors use a diagnostic clip and unobstructed
sight. Other active people use aggregate positions, without Jolt bodies.
The scheduled distance and delivery counters are separate from capsule motion.

One tick represents 1/60 second. After 120 warmup ticks, measure 600 ticks
without pacing. Each tick includes schedule selection, exchanges, actions,
movement, physics and validation of due counts. Process user plus system CPU
comes from Darwin getrusage. FrameStatistics reports nearest-rank p95.
The indexed limit is 4 ms at p95. Report elapsed wall time independently.
Peak process RSS is Darwin ru_maxrss in bytes, including startup, state,
scratch storage, verification and any requested checkpoint work up to the
sample. The limit is 512 MiB. Setup, hashing, checkpoint I/O and reporting
are outside the timed tick loop. This is a CPU simulation budget, not a
rendered frame target or sustained thermal test.

The work counters include warmup. Require 600,040 scheduled visits,
36,000 nearby decisions and poses, 72,000 vehicle updates and 12 active
exchanges. Validate the expected last due tick, action, cumulative distance,
event count and roster membership of each identity. Sleeping rows reflect
their last due tick. The digest covers slot-ordered records, final character
positions, vehicle position, speed and direction delay, and selected totals.
It does not certify full engine determinism.

### Background recovery

```sh
work="$(mktemp -d)"
"$demo" --living-world-check --population --record "$work/background"
"$demo" --living-world-check --population --restore "$work/background"
```

The fixed background fixture writes 10,000 six-byte records with an eight-byte
header inside the existing checkpoint store. Each process rebuilds the
reference before decoding. Only its exact canonical page is accepted. Restore
clears the destination arrays, compares all recovered fields, then advances
the background band alone through ticks 721–780 without membership exchanges.
The test compares the post-resume digest and rejects truncation, a changed
payload with a valid checksum, and overwriting an existing destination. It
does not restore the physics worlds or provide a general regional save format.
