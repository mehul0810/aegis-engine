# ADR 0271 — Bounded district simulation

Status — experimental local implementation.

## Decision

A game supplies a directed graph of local site IDs and current closed links.
DistrictNetwork uses bounded breadth-first search with sorted outgoing neighbors.
A disconnected destination returns nil. Exceeding the visit budget throws, so the
caller can retry without interpreting a deferred decision as an impossible route.
One graph has at most 512 nodes and 2,048 directed links. These are per-window limits.

DistrictSupply divides available units across at most 256 unique requests.
Priority precedes the stable rotating ID order. Allocation may be partial.
The caller owns the cursor, persistent inventories and rules for consuming grants.
No allocation sums untrusted demands. Each grant decreases remaining supply.

SimulationRelevance provides a three-interval policy for optional observations.
The host owns accepted tick accounting. Collision permissions, schedules, incidents
and economic transactions remain authoritative at every simulation step.

## Consequences

The [headless district](../development/living-world.md#headless-district-simulation)
uses existing population, schedule, weather, intersection, dormant page and checkpoint
contracts. A staged tick publishes only after every rule succeeds. The sample owns all
activity meanings and the 96-tick horizon. No engine-wide map limit, game economy,
background thread, save format migration or default quality change is introduced.
The independent consumer, scale and sustained performance gates remain open.
