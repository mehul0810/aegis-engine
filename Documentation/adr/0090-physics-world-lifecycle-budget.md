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
  tick. The bridge can use a world-owned worker pool during the synchronous
  update, with a process-wide limit of four workers and serial fallback.
  Raw C callers must synchronize destruction with every use of a world pointer.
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

## First world in a process

The [registration gate](../../Sources/Physics/CBridge/JoltRegistration.h)
checks the pinned library's version ID before calling `RegisterTypes`, which
would abort on a mismatch. It refuses a foreign factory or preinstalled
allocator hooks before registering defaults. Creation and cloning pass
through the same gate before reserving a slot. The factory object
has aligned process storage so its construction does not depend on the
library's unchecked heap allocator for the object itself. The first call
serializes initialization. No C++ exception from registration crosses the
bridge. Failure returns `AEGIS_PHYSICS_WORLD_CREATE_FAILED` before acquiring
a world slot and surfaces as `PhysicsError.simulationFailed`.

Registration mutates global dispatch tables. On a thrown failure, subsequent
creates in the process continue to fail. Discard the process and correct the
configuration before starting a fresh host. Other libraries must not mutate
Jolt global state while the bridge is active. After installing the defaults and the admission checks below,
the bridge records the factory and the five allocation, reallocation and
release function pointers. Every create and clone checks these identities
before taking a native slot. A mismatch returns the existing creation
failure without calling the replacement or publishing a clone mapping.
The bridge never reinstalls hooks over another owner's values.

This admission check assumes exclusive ownership. It cannot synchronize
with concurrent foreign writes, detect a change reversed between checks,
or protect objects already in use when another library takes over. Treat
unexpected ownership loss as a host configuration failure and restart
with a single Jolt owner. Do not attempt live hook repair.

The [isolated test](../../Scripts/test-jolt-registration.cpp) uses the pinned
headers with substitute registration functions. Run each case in a fresh
process after SwiftPM resolves dependencies. The real bridge uses the linked
library in `swift test -c release --filter PhysicsWorldTests` and in the
native snapshot route. The controls cover mismatch, foreign ownership,
throwing setup, partial registration and repeated admission. They do not
exercise genuine memory exhaustion. Internal Jolt allocations, fatal solver
scratch exhaustion and invalid native frees remain outside recovery.

After a release build, run `bash Scripts/test-jolt-admission.sh .build/release`.
The [linked test](../../Scripts/test-jolt-character-admission.cpp) temporarily
substitutes a foreign factory and then one forwarding function at a time
in a single-threaded process. It checks all six changes against creation and cloning, then
restores the originals to verify source state, clone mapping and stepping.
Restoration is safe in this fixture because the replacements forward to
the original allocator and no simulation runs during substitution.

## Null allocation during admission

The pinned macOS defaults return the results of `malloc`, `realloc` and
`posix_memalign`. A nonzero request can return null without throwing.
Before registering types the sole Jolt owner wraps those three functions
once and pairs each block with its matching deallocator. The ownership
check includes the installed wrappers. No hook changes when a world starts or stops.

On the calling thread, rigid body preparation and capsule construction
convert a null result for a nonzero request into `std::bad_alloc` inside
their rollback handlers. A failed resize leaves the old block with its
caller. The scope ends before broad-phase finalization or publishing the
capsule collision pointer. Nested scopes restore the previous policy.
Outside admission the wrappers do not introduce exceptions. The update
reserve below handles small ordinary allocation refusals during simulation.
This requires Jolt custom allocator support as enabled by the pinned build.

The [isolated control](../../Scripts/test-jolt-clone.cpp) substitutes
refusing defaults before registration in its own translation unit. It
checks failed resize ownership, the first three dynamic box requests,
initial mesh and hull storage and the first two capsule requests. Require slot
reuse, an intact survivor and successful stepping. The registration
probe also checks zero-size forwarding and concurrent thread isolation.

World creation and cloning also check allocations during construction,
after process registration and slot reservation. The pinned quad tree
destructor walks initialized roots. Reserve the first 256-node page before
constructing either layer, then transfer it through the existing aligned
allocation hook during synchronous system initialization. Both roots fit
that page. At capacities 193 through 256, also reserve one aligned
32,768-byte page before initialization. The pinned allocator rounds its
node capacity to 256-node pages and can use at most two. This adds up to
256 KiB of unused capacity across eight worlds, separate from scratch.
Transfer the second page once on the matching size and alignment during
body publication, periodic optimization or an incremental update.
Only the owning caller and dedicated workers bind that reservation.
Atomic exchange hands Jolt a real allocation it can free on another thread.
If unused, release it after joining workers and destroying the system.
Recheck any new matching aligned request on these paths, since matching
depends on the pinned allocation layout.
Other startup failures unwind the unpublished world and return the slot
with a capacity error. Clone mappings still publish only after restore.

The isolated control counts 20 backing requests through 192 bodies and 21
above that threshold for the default character capacity. At 1, 192, 193 and 256
(including the page-table transition), refuse each in both creation and
cloning. Require the source, mapping sentinel and slot count to survive,
then retry the clone and step both worlds. Recheck construction and
destruction order, page geometry and allocation counts on Jolt upgrades.
The incremental control places 255 moving boxes at x = i² / 32 metres
for i from 0 through 254. Require the spare page to survive seven rebuilds,
transfer during four ticks without a backing request, and require no new
page at insertion 256. Repeat with serial and two-worker updates, then
tear down on another thread. A dedicated worker check verifies isolation,
exact matching and single transfer even if the caller runs preparation.

### Solver job storage

The pinned serial and thread-pool job systems each initialize a free list
with one page of 2,048 jobs. Its first use requests 131,072 aligned bytes
on the tested arm64 release build. Create one job with a dependency before
accepting either system. It never queues. Releasing the sole handle frees
the slot and keeps the page for subsequent ticks. An unused system now
pays this cost too. Eight worlds and at most four pools bound these pages
to 1.5 MiB on this build, separate from scratch and thread stacks.

A failed page request may advance the free-list cursor. Discard the entire
unpublished system. A serial failure refuses world or clone admission.

### Worker pool admission

On macOS 14+ arm64, use the public Jolt JobSystem interface with a
private pool for each serialized rigid world. Jolt revision
`31563d34c249147beadee0eb61994dc3b65b57bf` aborts on dispatch semaphore
creation failure in both its pool and barriers. Its thread array counts
a new element before construction succeeds. Prepaying storage cannot
make these failure paths recoverable.

Keep serial execution available. Reserve at most four workers across
the process. Check both POSIX condition initializations (ready work and
barrier progress), allocate thread handles before launch and reserve
the job page before starting threads. Publish only a complete pool.
On launch refusal signal shutdown, join only the successful prefix,
then return slots. Workers enter the same tree and update allocation
scopes as the caller. No pool survives a failed startup.

One serialized Update owns one reusable barrier. Workers and the caller
drain the same FIFO. Wait for registered jobs, queued jobs and executors
including reference release. For the pinned one-step rigid graph, bound
20 initial job sites (19 in the pin) and one CCD batch by 32 handles
each, plus at most
one extra collision job per processed active body (256). This gives
928 jobs below the 2,048-slot page. Direct excess submissions return an
invalid handle. The solver depends on staying within the bound. Recheck
the graph before changing dependency, body budget, collision steps or
adding soft bodies, concurrent updates or external submitters.

The isolated clone control refuses each of six backing allocations
(pool, barrier, queue, thread handles, free-list table and page) for
one through four workers. It injects denial of either condition or
any thread launch for each size, checks joins, releases and slot balance,
and compares falling height with serial execution through tick 121
including refusal at 60 and retry at 120. It exercises a full job page,
one excess request, reuse and dependent work. These are controlled
failures. System-wide exhaustion, failures of valid POSIX teardown
operations and general solver recovery remain outside this contract.

### Worker wake policy

In the pinned rigid graph, executors return to the queue after each job.
Leave short chains to those executors when there are at most two queued
jobs per running job. Otherwise signal one sleeper, or broadcast for a
batch larger than twice the worker count. A lone job for a waiting update
caller only needs the caller signal. Idle pools still wake for direct
submissions. This heuristic changes neither job dependencies nor worker
admission. Revisit it before adding blocking tasks to this private pool.

For the #203 diagnostic, run `swift build -c release -j 2` and use the
same release Jolt object and benchmark source for both builds. From the
candidate root with a combined SwiftPM object, run the following in Bash.

```bash
set -eu
work=$(mktemp -d)
git archive 53808ebd6defdb417c95decb189eb0dee9cd701c Sources/Physics/CBridge | tar -x -C "$work"
for variant in baseline candidate; do
    bridge=Sources/Physics/CBridge
    if [ "$variant" = baseline ]; then bridge="$work/$bridge"; fi
    xcrun --sdk macosx clang++ -std=c++17 -O3 -DNDEBUG \
        -I .build/checkouts/JoltPhysics -I "$bridge/include" \
        "$bridge/AegisPhysicsBridge.cpp" Scripts/benchmark-jolt-workers.cpp \
        .build/release/JoltPhysics.o -o "$work/$variant"
done
for group in 1 2 3; do
    for variant in baseline candidate; do
        "$work/$variant" > "$work/$variant-$group.csv"
    done
done
echo "$work"
```

Use 128 falling boxes and 16 stacks of eight. Each pool size first checks
all 220 ticks against serial transforms within 0.0001 per component.
Each timed run warms up for 50 ticks, measures 170 at 1/240 s and checks
the last poses and scratch bound. Pool sizes describe admission, not
actual participation. Compare the median of 15 per-run means per cell.
Require at least 10% lower four-worker grid cost with no cell rising
more than 10%. Retain the distributions and peak scratch. Exclude
instrumentation and concurrent builds from timings. These local controls
cannot predict frame rate or select a worker count for a game.

### Incremental collision-tree updates

On the pinned single collision step, Jolt selects at most one dirty layer.
Its node IDs occupy up to 256 × 4 bytes and its centers up to 256 × 16 bytes.
Both arrays use ordinary allocation and are freed during preparation.
The calling thread can prepare an inactive world directly. Active worlds
can run the preparation job on that thread or a dedicated worker.

Try the installed allocator first. On a nonzero ordinary allocation refusal
up to 4,096 bytes, allow the update caller and dedicated workers to borrow
from 24 process-lifetime blocks (96 KiB plus bookkeeping). This budgets
two simultaneous arrays per possible caller or worker, shared across eight
worlds and four workers. Scan at most 24 atomic flags. Free recognizes
block addresses on any thread. Resize within capacity keeps the block.
Growth copies to normal storage only after successful allocation. Checked
admission and aligned page requests cannot draw from this pool.

The isolated control first saturates and drains the reserve outside a
solver, including failed growth and cross-thread release. A job queued on
a dedicated worker must borrow successfully. Then eight worlds advance
concurrently with two two-worker pools, an inactive layer, a singleton
and two 255-body layers. Require 28 small allocation refusals across two
ticks, full block reuse, equal falling heights after a normal third tick,
an unchanged static height and no remaining world or worker slots.

This bounds a specific recovery path. Other simultaneous small requests
can consume blocks. Other than the separately prepaid tree storage,
larger, aligned or excess requests retain the original allocator behavior.
No recovery is established after reserve exhaustion or under OS pressure.

### Shape admission

Input staging, primitive preparation, body creation, layer preparation
and capsule admission use the same conversion. Deep hull, mesh and compound
cooks keep Jolt's original policy. In the pinned `ConvexHullBuilder.cpp`
a planar face can own an incomplete edge ring during construction. Its
destructor expects a closed ring, so injecting an exception there risks a
fatal unwind. Reject clearly flat hulls before staging. The bridge measures
width along a normal from a long edge and a point far from that edge.
A width below 1 cm cannot contain the existing minimum 1 cm radius sphere.
The isolated test requires rejection of an oblique plane without a single
Jolt allocation. This geometric check does not predict every internal
degeneracy decision or make general third-party cooking safe under pressure.

These controls inject null results with memory available for exception
handling. They cannot establish recovery under actual system exhaustion.
The [periodic tree rebuild](0235-capsule-contact-admission.md) reserves
its known blocks separately before publication. An exception inside an
already mutating tree cannot safely restore the old tree.

## Rigid body admission

The bridge prepares shapes, creates the body, records its owner and prepares
the broad phase under the world lock. A thrown `std::bad_alloc` before
finalization refuses admission. If recording the owner or allocating the
single-body layer state fails, the bridge removes any owner record and
destroys the unpublished body. A refusal can
consume a token. It does not remove an existing collider during replacement.

The original geometry entry point still returns zero on refusal. The Swift
mesh and hull path uses `aegis_physics_try_add_geometry` to distinguish
`capacityReached` from `invalidInput`. The optional capacity output is
cleared on entry and set for exhausted body slots or tokens and caught
allocation failures. Supply separate storage for that output.

The [linked control](../../Scripts/test-jolt-character-admission.cpp) injects
a throwing first allocation for each supported shape path and the second
and third allocations for a dynamic box (body and broad-phase layer state)
with the pinned solver. Each case must refuse
the token, preserve a second body, reuse the remaining slot and step the
two-body world. Run it through the release checks below. Keep allocator
substitution confined to that serial test process.

This covers exceptions that unwind to the bridge before publication.
It does not establish leak-free unwinding inside arbitrary third-party
cooks, recovery from fatal internal allocations, solver scratch
exhaustion or failures after broad-phase publication.

## Swing-twist joint admission

The checked allocator scope covers constraint creation and the pinned
constraint manager's list growth. Jolt reserves space before assigning a
constraint index. If either allocation refuses, the bridge returns zero
and erases any unpublished joint record. A token may be consumed.
Swift reports `capacityReached` for this refusal, the 64-joint limit or
exhausted tokens. Freeing a slot cannot restore an exhausted token space.
The original C entry point still returns zero on refusal.
The isolated clone control refuses each request while adding a second
joint, checks both owner and solver counts, steps the original pair,
retries and removes both joints and all three bodies. This does not
change the fatal boundary for scratch exhaustion inside a running solver.

## Collision chain admission

Construct the single-subgroup filter and insert all memberships before
changing any body. Allocation refusal rolls back those new memberships.
Swift reports `capacityReached` on allocation or group token exhaustion.
The original C entry point still returns zero. On creation and release, invalidate all affected contact caches in a
separate checked scope before changing collision groups or waking bodies.
The pinned manager sets the invalid flag before its reset list grows. If
growth fails, stop the world and report `simulationFailed`. Rebuild instead
of retrying. The isolated test refuses each of the first two list allocations
during creation and verifies no published filters, refused stepping and teardown.
A release-time refusal retains both original groups and prevents another tick.
The isolated control verifies filter allocation refusal beside a live
chain, checks all four bodies, steps, retries and tears down both chains.
This does not establish recovery from a failure during publication.

## Capsule character admission

The bridge reserves both the owning records and Jolt's non-owning collision
list during world construction. At the current limit of 16 controllers per
world, a linear token lookup avoids allocating a hash node during admission.
The Swift handle table also reserves its capacity up front. Neither limit
defines how many people a game may simulate outside this active world.

Under the world mutex the bridge installs a strong reference before publishing
the collision pointer. It removes the pointer before releasing that reference.
A thrown C++ allocation failure during capsule construction returns the
existing capacity error without publishing a handle. A failed attempt may
consume a native token. Tokens are never recycled.

The [roster regression](../../Tests/Physics/PhysicsWorldTests.swift) exercises
64 replacements, stale handles, movement and cloning after removal. Logical
capacity refusal does not simulate heap exhaustion. Jolt allocations that
abort or return unusable storage internally remain outside this guarantee.

Run the [allocation control](../../Scripts/test-jolt-character-admission.cpp)
in its own process. It temporarily substitutes throwing allocation hooks for
the character-sized request in a serial world, restores the hooks, fills all
16 slots, checks native overflow refusal, moves the survivor and reuses its
slot. Never install these hooks in a host.

## Clone publication

The native clone validates distinct live body slots before it acquires a
second world. Its bounded mapping stays private until state restoration
succeeds. The caller may overlap the source and destination ID buffers.
On refusal the mapping is unchanged. Native tokens already issued are never
reused. A throwing owner insertion destroys the unpublished Jolt body before
the partial world releases the remaining bodies and its reservation.

Run the [clone control](../../Scripts/test-jolt-clone.cpp) in a fresh process.
It compiles the bridge directly to exhaust the test process's private token
counter on the second body. It also checks duplicate refusal, an overlapping
reverse mapping, source advancement after failure and world slot recovery.
The [release checks](../../Scripts/test-jolt-admission.sh) run both controls
with the pinned headers and release objects. Missing or ambiguous products
fail the check. Use a clean build if switching SwiftPM build systems.

```sh
swift build -c release -j 2 &&
bash Scripts/test-jolt-admission.sh "$(swift build -c release --show-bin-path)"
```
