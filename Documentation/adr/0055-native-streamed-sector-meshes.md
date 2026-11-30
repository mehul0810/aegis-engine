# 0055 — Admit and evict sector meshes in an opt-in native scene

## Decision

Use the existing registered-mesh budget and retirement code on the native
renderer and its Metal queue. A streamed scene can request one upload or
eviction per draw tick. The controller checks the current accepted view
before eviction and validates a new snapshot against installed handles.
An inadmissible mutation or snapshot leaves the last valid view drawable.

Commit a retaining command only after recording its submission with the
lifetime owner. This experimental path admits one active and one retiring
command. Keep the normal native path's existing submission policy.

The sample has a bundled starting mesh and two distinct synthetic neighbor
meshes. A sector must be available from the asynchronous request window and
installed in the renderer before movement can use it. Upload is synchronous
on the owner's executor. The source meshes are pre-authored in the sample
and the actor publishes their availability.

## Verification

Run the native sample with `aegis-demo --streamed-sector-route`.
`--streamed-sector-route-check` drives the same scene and mutation controller
with scripted input. The Metal readbacks check objective completion, starting
mesh eviction and byte-identical reset. A separate test holds a command on
a Metal event and verifies mutation admission, snapshot rejection and the
old and new pixels. A background smoke on M1 Max presented three drawables.

The sample uses declared logical charges. Visible traversal, representative
upload latency, physical memory, file streaming and multiple active frames
need additional evidence.
