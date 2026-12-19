# ADR 0219: Bound replay input independently of game state

## Decision

Introduce the experimental `ReplayInputBundle` as a small, checksummed fixed-tick
transition stream consumed by the existing `ActionInput`. Version 1 remains a
keyboard-only wire format. Version 2 adds normalized controller connection,
button and axis transitions without changing the existing keyboard initializer.
The caller owns identities, bindings, state, fixed-step policy and the decision
to record or replay. Decode validates the complete bounded record before a
cursor can feed input. See [the format and limits](../development/replay-input-bundle.md).

## Consequences

This slice gives a consumer deterministic input ordering and rejects malformed
or accidentally damaged records while preserving the existing keyboard trace
format. Controller events use the existing `ActionInput` reducer. Replay does
not add hardware discovery, focus policy or binding storage. A checksum does not
authenticate the source.

Keep timing and checkpoint evidence in a separate opt-in `ReplaySession`
envelope. It reuses the existing cursor, fixed-step clock and bounded
checkpoint comparator. The caller owns simulation, subsystem labels and
capture. This preserves standalone input compatibility and keeps rendering
out of core. Session V1 requires matching clock and JSON encoding behavior.
The demo compares same-device route image digests with a separate displayed
mode. Independent production replay remains open under #91.
