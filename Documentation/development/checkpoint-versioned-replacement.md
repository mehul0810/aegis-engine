# Generation-bound checkpoint replacement

[#146](https://github.com/mehul0810/aegis-engine/issues/146) owns reusable
transactional persistence and versioned migration. The existing
`CheckpointStore` already maintains two checksummed generations in an
exclusive private directory, uses bounded writes and file synchronization,
and publishes by an atomic rename. The versioned replacement contract adds
an exact prior observation and separate old/new schema validators at that
same publication boundary. Existing `load` and `save` callers keep their
original contract. The on-disk envelope is unchanged.

On the serialized storage owner:

1. Read `loadSnapshot()`. It returns nil only for an empty directory and
   throws for unavailable storage or two invalid slots. A snapshot identifies
   the selected checksum-valid generation and its bounded payload as well as
   the directory's local device/inode identity. It is not a save schema
   decoder or a durable token to carry to another process or machine.
2. Validate the game-owned source schema before decoding or transforming.
   Bound the transformation's working storage and output. Keep scene,
   objective, and regional semantics in the consumer.
3. Produce the replacement bytes and call
   `replace(_:replacing:validatePrevious:validateReplacement:beforePublish:)`.
   The old validator checks that the actual prior payload is accepted by the
   old-version reader. The new validator checks the complete replacement
   under its own version's contract. Use pure validators that do not publish
   or recursively call the store. The new payload is not accepted if either
   validator fails. Nil expectation is an explicit empty-directory
   precondition, not permission to replace any generation.
4. The store compares identity, generation and complete bytes against the
   selected last-good record both before staging and following the prepublish
   hook. `ReplacementFailure.stale` means do not retry blindly; load and
   validate the newly observed record and make a new game-owned decision.
   Even a same-bytes write advances the generation. A failed comparison,
   validation, write or cancellation publishes no new replacement. The
   selected last-good generation is retained on a successful rename.
5. Use the returned snapshot only after successful publication. Reload
   `loadSnapshot()` after reopening the directory or after a publication
   worker completes. In a serialized asynchronous caller,
   `CheckpointWriter.submitReplacement` uses the writer's validator for
   the new version, the supplied validator for the prior version, its
   existing one-operation admission and the existing scheduler's
   cancellation/publication protocol. Await the handle before acknowledging
   the save; do not read or write directly while it is outstanding.
   Include validators' captured data and migration working storage in the
   configured memory reservation.

If the latest-generation file is corrupt, the existing selection rule
can recover the older valid record; a stale snapshot from the corrupted
generation is rejected. Resume from the recovered and validated payload
rather than fabricating the missing record. A migration may then publish
over the invalid alternate slot while retaining the known valid slot. If
no valid record exists, replacement still throws the existing invalid-store
failure; it does not silently create a new game.

The compare-before-rename check is not an inter-process lock or a defense
against a concurrent hostile writer mutating the directory in the last
instant. The existing dedicated serialized owner is required throughout.
Directory identity is a local observation, not authorization or
authentication. SHA-256 integrity is not provenance. The engine cannot
automatically interpret game schema versions, establish downgrade
compatibility, or undo external effects. Neither this feature nor ordinary
file synchronization is evidence of recovery under every power-loss mode.

Regression source covers distinct validators, failed and cancelled
migration, generation changes despite equal bytes, wrong-directory
snapshots, corrupt latest-generation fallback, an injected changed prior
at the publication boundary and writer-scheduled cancellation/stale
replacement. It has not been run under the owner's test waiver. Freeze
storage size, autosave hitch, transformation memory, durability and recovery
budgets on a pinned independent consumer with actual entity/objective/stream
state; exercise interrupted writes and new/old-reader behavior in isolated
fixtures. No capability maturity or production save compatibility is claimed.
