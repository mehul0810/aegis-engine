# ADR 0281 — Reserve persistent capsule contacts and audit solver calls

## Decision

For [#13](https://github.com/mehul0810/aegis-engine/issues/13), reserve
the active contact list before the capsule joins either world roster.
At the [audited Jolt pin](0234-character-move-scratch.md), `MoveShape`
assigns a variable number of persistent contacts after `SolveConstraints`
can apply impulses. `StoreActiveContacts` can assign one additional floor or
sweep hit. Both paths use `Array::assign`, which reuses reserved capacity.
AEGIS attaches no character contact listener. Recheck the list type, both
assignment sites, the listener and collision limits when changing the pin.

The only accessible view of this array is const. The newly constructed
object and its member are non-const, exclusively held under checked
admission. The bridge reserves storage through that view before exposing
any reference. On refusal the existing owner releases the candidate, the
original actors stay usable and the caller can retry admission. Each admitted
capsule now holds 129 records even while idle. On the tested arm64 layout
that costs 16,512 bytes per actor or 264,192 bytes for 16, excluding heap
overhead. The build rejects payloads over 512 KiB per world. This charge
is separate from [temporary solver storage](0231-contiguous-physics-scratch.md).

## Per-operation check

Keep [rigid](0233-rigid-step-scratch.md) and capsule admission bounds.
Start each operation with an empty stack. After synchronous movement or
worker retirement, require an empty stack and an aligned high-water mark
within that operation's audited bound. Ignore earlier calls' peaks for this
check. A breach seals the world, discards contacts and follows the existing
`simulationFailed` path. Reconstruct a new world from known-good state.
Replaying the input on the changed world could repeat impulses. The separate
working watermark still allows an admitted step to complete.

The audit can detect a mistaken bound when the already funded arena allowed
the call to finish. Jolt still cannot accept a failed nonzero temporary
allocation or unwind a worker after true backing exhaustion. Invalid frees
and actual arena exhaustion remain terminal to that process. No general
recovery, hardware qualification or performance improvement is claimed.

## Reproduction

Run `bash Scripts/test-jolt-admission.sh .build/release` after a release
build. The isolated control refuses the specific persistent allocation and
requires both rosters to remain unchanged, a successful move and a full
roster on retry. On first movement against 128 floors, require zero ordinary
Jolt allocator requests and the same backing pointer. This control observed
one request and 16,384 bytes of new list storage before the fix.

Lower only the private postflight comparison in the control. Exercise a
sensor with serial and two-worker updates and a capsule after a larger
rigid step. Require joined jobs, no readable failed state or contact batch,
no repeated tick, released slots and successful fresh worlds.

For a longer regression on the same host, run
`AEGIS_TEST_PHYSICS_SOAK=1 AEGIS_TEST_PHYSICS_LONG=1 swift test -j 2 --filter PhysicsSoakTests`
and the release `aegis-demo --snapshot-interaction-check`. On M1 Max,
macOS 27.0.1, Swift 6.4, three 10,800-tick debug worlds matched within
0.0001 m. For 64 bodies and one controller after 120 warm-up ticks,
the first world's p95 was 3.262 ms against a 16.667 ms local limit.
Peak temporary storage was 1,150,624 bytes against the 16 MiB reservation.
Two waves of two 600-tick worlds each matched 50,665 events per world and
released all 33,554,432 shared reserved bytes. These are synthetic physics
measurements. Display timing and independent production workloads require
separate evidence.
