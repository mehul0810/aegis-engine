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
to shelter. A vehicle holds the crossing until tick 3. A local avoidance
query checks that the direct velocity is unsafe while the vehicle occupies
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

After the saved events resume, the same check shifts the three-resident
window from sectors 1–3 to 2–4. A mismatched payload must leave sectors 2
and 3 available. Retry must load only 4. A pedestrian crosses first while
a planar vehicle waits three ticks, then proceeds once the junction is
clear. The pedestrian returns to sector 2 and only sector 1 reloads on
the reverse shift. These are direct assertions after the original 24
checkpoints. They exercise neither Jolt wheel contacts nor rendered traffic.
