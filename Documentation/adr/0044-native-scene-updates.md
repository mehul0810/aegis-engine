# ADR 0044 — Let explicit native scenes own their updates

An explicit native scene can supply a main-actor reducer. The native host passes
the last accepted snapshot and a normalized input sample once per draw callback,
even when GPU admission skips that frame. Elapsed time is capped at 100 ms.
Axes are clamped to −1 through 1. Nonfinite values become zero. The game owns
the update and reset rules. A headless test can supply the same input through
`NativeStreetSceneSession.advance`.

A reducer can return nil to retain the current snapshot. A new snapshot must
reference only the initial upload table. Rejected updates retain the last valid
snapshot and are counted by the window probe. The upload table stays fixed for
the session. Host-owned frame timing still drives the street lab when no explicit
scene is supplied. This path provides a variable elapsed-time input sample.
Fixed simulation timing, replay, and a stable input action schema remain open.
