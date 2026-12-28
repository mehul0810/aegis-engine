# ADR 0293: Recheck render overlap before publication

For [#127](https://github.com/mehul0810/aegis-engine/issues/127), the renderer
keeps ownership of both generations during preparation. The coordinator
remembers the reserved bytes supplied at transition start. Each subsequent
detailed evaluation must report the overlap still required for that pending
change. A larger estimate may consume reserved headroom. If it exceeds
the reservation, cancel publication even when the proposed rank is lower.

An invalid rank tuple or zero overlap also revokes unused and pending offers.
The caller must still finish an invalidated transition to retire it. The
existing cooldown applies. A later smaller estimate cannot revive it.
The coordinator cannot allocate or free the caller's resources.

Run `swift test --filter OptionalWorkOrchestratorTests` and the release
`aegis-demo --snapshot-interaction-check`. On Metal, the latter holds both
target sets, injects a one-byte shortfall, then retries with the same funded
target after cooldown. This covers a synthetic decision sequence. Actual
pressure, presentation and independent route qualification remain open.
