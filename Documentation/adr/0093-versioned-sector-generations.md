# ADR 0093: Versioned sector generations and seam transitions

## Status

Proposed for review.

## Context

`WorldSectorStream` bounds asynchronous work and admits one complete generic payload at a time.
It does not define how renderer, collision, and walkability payloads identify the same sector
generation, how neighboring sectors declare their connection, or what a consumer should do when
the next sector is unavailable. The asset pipeline, render graph, host lifecycle, collision
bridge, and full residency accounting are separate workstreams and are not ready to share a
runtime owner.

## Decision

Add a typed, in-memory version 1 `WorldSectorManifest` in Core. Each manifest names a
game-selected sector and content generation, an absolute `WorldPosition` origin, finite
game-selected local bounds, reciprocal seam IDs, and a declared resident byte cost. Each manifest
accepts a caller-selected seam limit up to a fixed 64-link safety ceiling, checked before the
engine allocates its lookup set. The engine does not limit total map extent or absolute
coordinates. Existing stream and window budgets continue to bound active sector count and
declared bytes.

Tag renderer, collision, and walkability values with the manifest version, sector ID, and
generation ID. A `WorldSectorGeneration` can be constructed only when all three revisions match.
`WorldSectorStream.Request` also includes the generation ID. The
`WorldSectorGeneration.makeValidatedStream` entry point wires a validator that checks the returned
manifest's sector ID, generation, origin, and declared cost before admission. Synchronous window
callers pass the same matcher to `reconcile`. The generic stream/window APIs retain a permissive
validator default for non-manifest payloads and source compatibility; callers using manifest
payloads through those generic APIs must provide the matcher. Use the complete value as one stream
payload so no consumer component becomes visible from a partial load. Load failure leaves the
generation unavailable; the existing stream retry remains explicit.

For a resident generation replacement or relocation, keep both the old and candidate requests in
the active set while staging. The candidate is admitted only when it is complete and the combined
resident and pending costs fit the usual window budget. Then update the active set to the new
generation alone. Insufficient overlap capacity rejects the request and preserves the old
resident set.

Reciprocal seam metadata supports connectivity checks. The caller supplies explicit transition
intent: seam crossing, reset, teleport, or generation replacement. An unavailable adjacent
destination holds movement at the seam. An unavailable reset, teleport, or replacement retains the
currently visible generation until the destination is ready. A ready destination advances across
the seam or applies the requested relocation/replacement. Replacement requires a different
content generation of the same sector; consumers request teleport separately. Consumers still own the actual player,
camera, renderer, collision, and navigation state changes.

### Opt-in tick activation

Within the package, use one `WorldSectorActivation` per visible sector. The first resolved request
for a tick fixes a complete snapshot for that tick. A missing or mismatched payload or an
unrepresentable local origin retains the previous snapshot, including its frame origin. A retry
requires a later tick. Stop the owner when the sector leaves the active set. Submitted frames
use the existing [bounded frame lifetime](0136-generic-scene-frame-lifetime.md) to hold a snapshot
across window eviction. This keeps platform types out of Core and leaves the public stream API
unchanged. Consumers still own stream requests and resource budgeting beyond the window.

## Alternatives

- An unversioned tuple does not reject stale collision or walkability data paired with new render
  content.
- A general serialized manifest and asset ID scheme would preempt the separate asset pipeline
  contract before it has a consumer.
- Wiring renderer, physics, navigation, and host lifecycle together here would cross the current
  subsystem boundaries and the owner's requested scope.

## Validation

Headless synthetic generation fixtures exercise forward and reverse traversal over 5-sector and
5,000-sector worlds with the same three-sector active window and a 192-byte declared residency
budget. They check reciprocal seams, coincident render, collision, and walkability endpoints,
Double world positions, local rebasing for the path and camera in both directions, and retry/re-entry
behavior. Each neighboring fixture proposes the same boundary spawn; the synthetic content policy
assigns it to the lower sector and checks that ownership stays stable across traversal. This is a
consumer-policy fixture, not engine-owned spawn filtering. The generation tests do not report
timings.

The separate `aegis-benchmark --world-window-check` report measures forward traversal through a
generic `Data` window over 5-sector and 5,000-sector worlds, with a fixed three-sector active
window. Its route elapsed times and declared-residency peaks belong to that benchmark only; they
are not timings for the versioned generation fixture or a normalized performance comparison.
Indexed generation lookup keeps ID-only queries constant-time as the active set changes.
Additional headless checks cover unavailable and slow loads, explicit retry, stale payload
rejection, generation replacement with and without overlap budget, and complete generation
admission.

These tests establish logical declared-byte residency only. Native visible traversal, physics and
navigation adapters, GPU upload hitches, Metal/OS physical residency, and displayed frame pacing
remain unverified.

## Consequences

Core provides a version and atomic content boundary without depending on render or physics types.
This is an in-memory integration contract, not a persisted wire format or a production traversal
implementation. Future consumers must map their own content handles to the shared revision and
keep the previous visible generation until an unavailable relocation target is complete.

## V1 walkability corridors (#35)

The caller selects an ordered corridor of at most 65 sectors and supplies
one seam ID per crossing. Bind each seam to a walkable perimeter cell
with `SectorWalkability`. The game must update its generation when portals
or cells change. Both sides must advertise the matching seam and neighbour.
Use `SectorWalkability.route` on the active window and check the returned
generations again before movement. Replace the whole result on failure.
Unload, stale or ambiguous generations return unavailable. A crossing costs
one expansion in addition to local breadth-first search. A refused query
returns no partial path. Tile cells are local and unchanged by rebase.

Run `swift test -j 2 --filter WalkabilityTileTests`. The three active
2 × 1 grids require five expansions in either direction, including two
crossings. Four must refuse. Changing the logical sector range from three
to 1,000,003 keeps the active work fixed. No global path selection or
crowd behaviour is implied.

See [reverse lane admission](../development/playback-and-weather.md) for the native three-generation test.
