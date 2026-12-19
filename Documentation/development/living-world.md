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
advanced page. A third event moves the actor back into sector 2 after reload. This restores world deltas and pending events only.
`Scripts/test-demo-arguments.py` also checks refusal to overwrite, failed
restore after truncation and recovery from the original bytes.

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
