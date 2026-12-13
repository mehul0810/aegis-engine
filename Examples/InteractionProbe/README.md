# Interaction probe v1

This standalone SwiftPM client pins the public engine and Jolt revisions.
From this directory run `swift build -c release --force-resolved-versions`
and then `.build/release/InteractionProbe` three times in separate processes.

Each process runs 60 untimed steps and 1,800 timed steps at a simulated
60 Hz without pacing. Every second it applies one upward impulse to each
of 64 spheres, releases held input on focus loss, taps a key after refocus,
moves menu selection, opens and closes a submenu and submits overlay content.
Every body must stay within the vertical bounds, settle by the end of each
second and rise after each subsequent impulse. Each run must finish all 31
input sequences. The nearest-rank p95 limit of 4 ms is an experimental CPU
budget for this loop, about one quarter of a 60 Hz interval. The maximum
is reported separately. Failures terminate the process with a nonzero exit.

The JSON includes a hardware snapshot. Timings include transform reads
and assertions. This is a synthetic integration workload. It exercises
neither AppKit layout nor physical input, GPU rendering or visible frame
delivery. The fixture shares the engine repository and cannot stand in
for independent game acceptance.
