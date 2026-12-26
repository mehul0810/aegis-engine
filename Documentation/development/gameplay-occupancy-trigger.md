# Occupancy-triggered gameplay composition (#87)

GameplayTrigger converts bounded complete snapshots of game-authored
trigger occupancy into existing GameplayCompositionV1 state transitions.
Each authored trigger maps a stable ID to a machine and enter/exit inputs.
At most 64 triggers are configured; each snapshot has exactly one boolean
observation per trigger. Unknown or unloaded geometry cannot masquerade as
an exit: incomplete, unknown or duplicate snapshots are rejected. Initial
state is unoccupied; emit on empty-to-occupied or occupied-to-empty changes
only, sorted by trigger ID.

The existing composition transaction validates actions, rules and provider
availability before committing. If any transition fails the tracker and
composition both retain their earlier state and the same tick can retry.
Repeated snapshots on later ticks yield no new directives or composition
revision. Repeated/out-of-order ticks fail. Consumers dispatch only returned
committed directives and own external side-effect delivery/persistence.
This is not exactly-once durability across crashes or a deferred event queue.

The consumer owns volume definitions, occupancy geometry, safe unloaded
state, collision filtering and other game rules; keep one tracker bound to
the same composition and serialize all modifications. No general-purpose
world geometry allocation is introduced. Regression source checks stable
ordering, repeated observations, missing volumes and failed multi-transition
rollback. Functional execution, persistence and integrated physical consumer
evidence remain outstanding.

## Persisting occupancy edges

Use the opt-in bounded binary checkpoint after a committed observation.
Magic AEGTCP01, definition revision UInt64, committed tick UInt64, count
UInt16 and sorted trigger / machine / enter / exit UInt16 identifiers plus
one occupancy byte are big-endian. Maximum size is 602 bytes for 64
definitions. The owning game must bind the definition revision to reviewed
trigger definitions and geometry; the embedded identifiers alone do not
authenticate geometry or saved data. Use its authenticated save owner and
one transaction including composition state, world state and any effect
outbox. A fresh tracker accepts a checkpoint only with the exact matching
definitions and canonical data, and never dispatches actions while loading.
The first later complete observation therefore does not repeat existing
entry edges. Malformed data does not partially restore occupancy; replayed
or earlier ticks are refused. This is not exactly-once delivery of effects
outside the tracker or an end-to-end durable save implementation.
Regression source covers restored edges, invalid data, and repeated ticks;
not executed. Integrated restart and production gates remain open.
