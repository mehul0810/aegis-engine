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

The sample bundles three original synthetic V3 static mesh packs. The boot
tile is decoded before AppKit starts. Sector requests use the bounded pack
decoder from a worker task and validate the decoded mesh against its declared
512-byte logical reservation. Two load slots and a three-sector window bound
the work. A sector must have a decoded payload and an installed handle before
movement can use it. Upload remains synchronous on the owner's executor.
Decoder scratch and GPU bytes are separate from sector accounting.

## Verification

Run the native sample with `aegis-demo --streamed-sector-route`.
`--streamed-sector-route-check` drives the same scene and mutation controller
with scripted input. The Metal readbacks check objective completion, starting
mesh eviction, repopulation from the bundle and byte-identical reset. The
check also rejects a valid boot pack under an insufficient reservation. A separate test holds a command on
a Metal event and verifies mutation admission, snapshot rejection and the
old and new pixels. A background smoke on M1 Max presented three drawables.

The sample uses declared logical charges. Visible traversal, representative
upload latency, physical memory, production file streaming and multiple
active frames need additional evidence.
