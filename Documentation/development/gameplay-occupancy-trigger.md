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
