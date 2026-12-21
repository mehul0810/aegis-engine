# Sector checkpoint experiment (#146)

Build with `swift build -c release` on macOS. Run `python3 Scripts/test-sector-checkpoint.py` for a disposable process-level check. The CLI is `aegis-demo --sector-checkpoint ACTION DIRECTORY`. Use a dedicated, existing, empty private directory that no other writer can change. Never use a player save location. Actions are middle, goal, autosave, restore, migrate and interrupt. The last exits with code 73 just before publication. Normal commands exit after one result. The synchronous route uses the same scene and interaction code as --sector-route.

AegisAssets.CheckpointStore reserves checkpoint-0, checkpoint-1 and checkpoint.pending. One serialized owner supplies a bounded payload of 1 to 65,536 bytes and a side-effect-free validation callback. The staging hook may throw to cancel and must not reenter or mutate storage. Use off the frame loop. Store files hold an eight-byte big-endian generation, payload and 32-byte SHA-256 over generation and payload. At most three such files are needed. The checksum detects damage, without authentication. The reader skips structurally invalid slots, selects the highest valid generation and rejects a wholly damaged pair. Unknown schemas, semantic errors and I/O failures fail closed. A new write syncs a staging file before atomic rename into the opposite slot. A process exit before publication leaves the previous generation intact. The next save reclaims the reserved staging name. No power-loss or cross-writer guarantee is made.

Each store retains one open directory descriptor shared by its copies and
writers. Keep the directory readable, writable and at the same location.
If it disappears or another directory takes its place, a detected identity
mismatch throws `CheckpointStore.Failure.unavailable`. Never interpret this
as a new game. Restore the original directory and retry, or explicitly open
a different store after draining all pending work. Directory checks and
publication are separate operations. If the path moves after the last check,
the write still targets the original directory. The caller must continue to
exclude concurrent changes to the contents of that directory.

The sample owns the v1 distance and completion fields. It migrates them into v2 player position, beacon objective and ordered resident sector IDs. Restoration validates the lane and expected neighbors and rebuilds the WorldSectorWindow through scene creation. No live GPU objects are serialized. This synchronous fixed-content window does not cover asynchronous loads, arbitrary entity graphs or an independent game.

The process test caps synchronous operation time at 50 ms, each invocation at 3 s, process peak RSS at 256 MiB and aggregate sample files at 4 KiB. It includes process startup in wall time. This is a blocking cost sample, without a presented-frame hitch trace. Qualification still requires an independently pinned game route, appropriate entity and streaming semantics and frame measurements.

## Autosave

Use one `AegisAssets.CheckpointWriter` per private directory on a single
serialized owner. Construct the store and configure the job system before
play. Supply a bounded, pure, sendable validator for the current and prior
payloads. Include validator memory and captures in the job estimate, at
least 1 MiB. This is scheduler accounting, not a physical allocation cap.

Both this writer and `WorldStateGroup.Writer` also accept `runtime:` in
place of `jobs:`. Use a running EngineRuntime with a job configuration.
The runtime enforces admission, memory and shutdown for these writes
alongside its other jobs. A busy worker can delay simulation jobs. See
the [rendered comparison](snapshot-route.md#autosave-across-rendered-frames).

```swift
let writer = try CheckpointWriter(store: store, jobs: jobs,
    estimatedMemoryBytes: CheckpointWriter.minimumReservation, validate: validate)
let ticket = try writer.submit(snapshot)
// Continue simulation. On a later tick, inspect ticket.outcome.
// At a safe boundary outside the same worker pool, wait for publication.
try await ticket.value()
```

Submission copies 1–65,536 bytes and returns without waiting for I/O.
Keep one ticket until acknowledged. Overlap throws `CheckpointWriter.Failure.busy`.
Job admission can also fail. Retain the dirty state on failure and capture
the latest snapshot at the next opportunity. Release completed tickets.
The caller must bound serialization work and any retained error data.
Do not load, migrate or write the directory concurrently.

Use `ticket.cancel()` to request cancellation. Cancelling just the task
awaiting `value()` can end the wait while the job continues. A nil
`outcome` means it has no final result yet. A request after the last
check before rename can still yield a successful save. For graceful exit
finish the save before shutting down the scheduler. For forced cancellation
drain the scheduler before reusing storage. A timeout leaves work live.

The headless `autosave` action captures at 9 m and continues another 90
ticks to the completed 18 m objective before waiting. The receipt reports
the live state. A fresh restore must recover the earlier incomplete objective.
The script also refuses an autosave under the child file limit and checks
the prior goal. The 5 ms submission budget includes snapshot encoding,
copy and admission. The 50 ms operation limit includes continued simulation
and shutdown. Neither measures presented frame pacing.

## Write limits and retry

Handle `CheckpointStore.WriteLimit.outOfSpace` by freeing space or resolving
the quota before retrying. For `.fileTooLarge`, check the storage provider's
file limit. The payload bound still applies. Other staging I/O errors report
`CheckpointStore.Failure.unavailable`. The store preserves errors thrown by
the caller's validation and cancellation callbacks. Keep the last committed
state until save succeeds and serialize retries through the same owner.

The sector test runs one native goal writer with a 32-byte soft file limit
and SIGXFSZ ignored in that child alone. Its diagnostics use pipes. The
writer must report a file-size refusal without a path or Foundation error
details, remove staging and leave both generations byte-identical. Fresh
processes must restore the migrated state, retry normally and restore the
completed goal. The failed process has no operation timing receipt.

`CheckpointStoreTests` separately injects space, quota and file-size errors
after a 32-byte prefix of a maximum-payload save. Neither check fills a
volume, changes machine settings or establishes recovery from power loss.
