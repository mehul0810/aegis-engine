# ADR 0219: Bound replay input independently of game state

## Decision

Introduce the experimental `ReplayInputBundle` as a small, checksummed fixed-tick
keyboard transition stream consumed by the existing `ActionInput`. The caller
owns identities, bindings, state, fixed-step policy and the decision to record
or replay. Decode validates the complete bounded record before a cursor can feed
input. See [the format and limits](../development/replay-input-bundle.md).

## Consequences

This slice gives a consumer deterministic input ordering and rejects malformed
or accidentally damaged records. A checksum does not authenticate the source.
The format does not reproduce simulation state or capture images, and it does
not satisfy the full replay or independent consumer gates in issue #91. Extend
the existing capture and game-owned state paths under separate validated scopes.
