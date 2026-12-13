# ADR 0090: Bound active Jolt world scratch reservations

## Status

Accepted for experimental qualification. The cap is a bounded foundation, not
production physics acceptance.

## Context

Each `AegisPhysicsWorld` owns a 16 MiB `TempAllocatorImpl` buffer. Jolt's pinned
allocator aborts the process when a temporary allocation exceeds the available
buffer. The existing per-world body/controller limits did not bound the number
of simultaneous worlds, and cloning creates another independent Jolt system.

## Decision

- Admit at most eight live worlds process-wide, including clones. Each accepted
  world reserves one fixed 16 MiB scratch buffer, for a maximum scratch-buffer
  capacity of 128 MiB across admitted worlds.
- Acquire and release admission through an atomic native counter. C++ exceptions
  caught by `create_world` and the clone path release their reservation and
  return a failure code; reaching the world cap returns `capacityReached`.
  Exceptions during one-time Jolt registration and Jolt's low-level allocator
  failure path are not qualified by this change.
- Keep the Swift `PhysicsWorld` as the owner of its native handle. Its public
  operations are serialized per instance, and each `step` call synchronously
  performs one update of at most 50 ms. Callers choose the execution thread and
  fixed-step schedule and must order the movement inputs and step for a whole
  tick; the bridge creates no simulation worker. Raw C callers must synchronize
  destruction with every use of a world pointer.
- Treat the 128 MiB figure as scratch capacity only. It excludes Jolt system,
  shape, body, controller, clone snapshot and caller allocations. A single
  update can still exceed its 16 MiB scratch buffer and abort, so this change
  does not establish graceful recovery from allocator exhaustion.

## Consequences

The engine now has a deterministic process-wide admission limit for a known,
large per-world allocation. Constructor and clone calls fail before allocating
another world at the cap; destroying a world returns its slot for reuse. The
limit may be too low or high for a consuming game, but raising it requires
representative peak-memory evidence and a broader budget for non-scratch Jolt
allocations. Shared Jolt factory ownership and game-specific traction/contact
behavior remain unresolved.

## Validation

Synthetic tests fill the world cap, verify constructor and clone admission
failures, release a world and verify slot reuse, race concurrent admission
attempts, and repeat create/step/read/destroy cycles while making concurrent
calls on one world. On commit `624537e`,
`swift test -j 2 --filter AegisPhysicsTests.PhysicsWorldTests` passed all 23
physics tests. `swift test -j 2` passed 414 tests across rendering (202, with
one opt-in foreground AppKit probe skipped), physics (23), and core (189), with
zero failures. `swift build -c release -j 2` completed successfully in 123.09
seconds. These tests qualify the wrapper contract only; they do not exercise
scratch-buffer exhaustion, hardware performance, game integration or vehicle
behavior.

## Contact delivery after overload

[Contact delivery tests](../../Tests/Physics/ContactDeliveryTests.swift) exercise
a 48-contact sensor with an eight-event limit. An overflowing batch is discarded
in full. After removal events drain, the remaining eight identities persist.
A separate 12-contact test verifies that rejecting a step after scratch spill
does not advance the tick and that rebudgeting restores delivery. Neither case
exercises exhaustion of the final Jolt scratch arena.
