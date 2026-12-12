# ADR 0166: Separate native overlay presentation from game controls

## Context

The generic host can collect [action events](0164-native-scene-input.md).
A paused game must keep navigation responsive, show current controls after a
remap and avoid advancing simulation through a focus interruption.

## Decision

Keep a value-based menu stack and an optional AppKit overlay in AegisPlatform.
The game supplies text, selection, actions and caption lifetime. The native view
keeps input focus while buttons report their labels, selection and activation.
Selection uses a visible marker plus a change in contrast. Menu transitions are
instant. A scroll view wraps long content, brings the selected row into view and
allows paging without moving the selection. The overlay does no file I/O and
introduces no independent event queue, engine target or graphics pass.

Limit navigation to eight pages of up to twelve items. Validate the selection,
a scale of 1–1.5 and UTF-8 limits of 128 bytes for a heading, 192 for each
item and 256 each for a hint and caption. Invalid content cannot be constructed.
Detached overlays discard their action callback. The host leaves AppKit and
game-specific commands outside Core.

The [interaction lab](../../Samples/NativeWindow/SnapshotInteractionLab.swift)
owns pause, controls, launch readiness and two-second simulation captions.
The sample advances a bounded 60 Hz clock only during focused play. It clears
pending launches on interruption and resets elapsed time before resuming.
Options and remaps last one session. A failed physics or entity step stops the
sample and displays a restart instruction. The simulation cannot roll back a
native physics step after it has executed.

## Consequences and evidence

SwiftPM now links the existing AegisPhysics product into the demo target.
Consumers can still choose the separate libraries. Overlay pixels belong to
AppKit and are outside Metal readbacks. The [lab checks](../development/interaction-lab.md)
cover injected actions, offscreen navigation and simulation, with separate
Metal checks for motion and stale bounds. Full native presentation, physical
controller latency, hardware disconnect and an independently pinned game
remain open. Revisit this design if consumers need persistent settings,
rich text entry, independent controller focus or in-renderer UI capture.
