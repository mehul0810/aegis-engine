# Exact generation request and selective mesh mutation guards

Implementation slice under [#95](https://github.com/mehul0810/aegis-engine/issues/95).
Existing sector activation, registered mesh replacement, residency leases and
retaining Metal submissions already own data and retirement. This change
strengthens their lookup/mutation boundaries instead of adding a parallel
resource store.

A request-qualified sector lookup checks the full admitted request: sector
identifier, generation identifier, origin and declared resident cost. The
same check applies to local-origin queries and the async stream's failure
lookup. Legacy identifier/generation queries remain available where the
consumer intentionally has only the key. A mismatched full request never
returns another payload, transform or error associated with that key.

Each registered street mesh has an existing per-admission renderer identity
marker. Consumers can now snapshot that marker with its handle, without
retaining textures or buffers, and conditionally replace or evict only that
exact generation. An unrelated neighbor mutation leaves the token valid;
replacing the mesh, evicting/reusing its identifier, or replacing the entire
table invalidates it. An unrelated handle's token cannot authorize mutation.
Whole-table replacement and adding new handles also accept the existing
whole-table revision, for proposals prepared against a prior visible table.
The native street stream captures that revision before calling game-owned
change selection and rejects a reentrant/stale proposal before applying it.

Existing upload and retirement budget checks remain authoritative.
Conditional rejection precedes allocation or accounting changes; accepted
mutation uses the same atomic publication and completion-owned residency
leases as the existing path. Callers using the new token-based operations
must capture a token before preparing content, not after preparing it.
Compatibility calls that omit a token act on the currently installed
generation and must remain on the owner's synchronous executor.

Regression sources: `swift test --filter WorldSectorQualifiedLookupTests`
and `swift test --filter SceneMeshResourceTableTests` on a supported host.
The focused mesh case checks unchanged-neighbor validity, stale handle reuse,
foreign-handle refusal, whole-table revision refusal and unchanged logical
bytes on rejection. No tests/build executed for this draft. Generic snapshot
renderer material-generation sharing, physical two-sector/two-frame image
evidence, independently pinned consumer acceptance and measured cost remain
open under #95. No maturity promotion is claimed.
