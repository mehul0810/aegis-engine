# Bounded declarative gameplay composition (#148)

The existing [GameplayRules](runtime-probe.md#physics-and-gameplay-143-148)
provides deterministic transitions within one game-owned state machine,
returning numeric action IDs and refusing an absent provider. The new
`GameplayCompositionV1` routes a single bounded batch across multiple
existing machines and binds their rule actions to one explicit numeric
catalog. No ECS replacement, executable extension loader or scripting
runtime is introduced.

Use the in-memory typed initializer or load JSON through
`GameplayCompositionDocument.decode` (AegisAssets). Example local room
interaction and light cue:

```json
{"schemaVersion":1,"actions":[{"id":10},{"id":20,"provider":5}],
 "machines":[
  {"id":1,"states":[1,2],"start":1,"rules":[{"from":1,"input":1,"to":2,"action":10}]},
  {"id":2,"states":[1,2],"start":1,"rules":[{"from":1,"input":1,"to":2,"action":20,"provider":5}]}
 ]}
```

The format contains only version, numeric IDs, bounded arrays and optional
numeric provider references. Unknown fields, malformed shapes and wrong
types fail with a source field; numeric cross-reference failures identify
a machine and rule. JSON input is capped at 256 KiB with a structural
token gate and bounded array decoding. Only UTF-8 is accepted. Object
member names are checked for duplicates before the typed decoder,
including escaped spellings; an unknown field is still refused.
The underlying JSON parser is not a canonical signing format;
consumer-owned provenance and catalog authentication remain external.

Validate 1–256 distinct nonzero action IDs, up to 32 providers,
1–32 unique machines and at most 1024 total rules. Each machine retains
the existing GameplayRules' 128-state and 256-rule caps, valid start
and unique state/input requirements. Every rule's action and provider
must exactly match the catalog; an author cannot omit a required
provider on a transition. The game decides what actions mean.

Install an available provider on the serialized game owner before using
its actions. Availability changes propagate transactionally to all
referencing machines. The returned lease distinguishes this provider
installation from a later one, even with the same numeric ID. A
provider cannot be removed using a stale lease. No provider code is
loaded. The private owner identity distinguishes independently
constructed compositions and is not a persisted gameplay ID.

```swift
let lease = try composition.installProvider(5, expectedRevision: composition.revision)
let batch: [GameplayCompositionV1.Input] = [
    .init(machine: 1, value: 1), .init(machine: 2, value: 1)
]
let plan = try composition.prepare(batch, expectedRevision: composition.revision)
// Check consumer-owned data effects/capacity without dispatching the preview.
let committed = try composition.commit(plan)
// Only now interpret committed action IDs; providerLease remains tied to lease.
```

Prepare stages up to 64 inputs in supplied order on copies of the existing
machine values. A rejected input returns its index and machine without
advancing any committed state. A plan can be discarded without changing
the owner. Commit checks the exact owner and revision, atomically installs
the candidate machine state and returns its ordered directives. A stale
plan cannot commit twice or after availability changes. `advance`
combines both steps. Closing releases rules and provider leases and
invalidates every outstanding plan. Operate using one serialized owning
value. A Swift value copy represents the same logical owner and carries
the same private UUID; it must not be used concurrently or as an
independent session. To create an independent owner, construct/decode a
new composition rather than copying one. Old plans work only against the
matching current revision of that logical owner. Value copies retained
by the caller (including old plans) are not automatically mutated or
revoked; drop them rather than allowing multiple divergent owners.
Provider leases are private-lifetime tokens, not persistent IDs.

This is transactionality for composition state **only**. The game owns
its entity, resource and UI effects. Integrate in one synchronous tick
and use its own transaction or effect outbox as needed; do not dispatch
preview directives or perform irreversible side effects before commit.
Check a directive's provider lease with the current owner when using it.
The existing PhaseEvents path remains available to order the game's
committed effects; no entity handles are stored in the JSON.

Regression source covers the room interaction and a separate work-task
progression, all-or-nothing batches, absent/reinstalled providers, stale
and foreign plans, version/reference/schema diagnostics and input/byte
budgets. Tests/builds have not been run for this draft. Independent
pinned consumers, durable checkpoint/replay, actual entity effect
transactions, failure/recovery integration and measured rule/dispatch
budgets remain open. No capability maturity promotion follows from
this implementation.

## Restart checkpoint

The bounded checkpoint contains magic AEGGCP01, consumer-owned nonzero
definition revision UInt64, committed revision UInt64, machine count UInt16
and sorted machine/state UInt16 pairs; numbers are big endian. Maximum
size is 154 bytes (32 machines). Bind the definition revision to exact
reviewed authored definitions, and use the existing trusted save owner for
payload authentication, corruption detection, durable publication and
version migration. A matching number alone is not authentication.

Restore into a fresh validated composition at revision zero before
installing providers. Validate the complete ordered machine roster,
known states, byte count and definition identity before publishing.
Restoration advances revision relative to the checkpoint and emits no
directives. Provider availability must be established again on the new
owner, never restored from saved leases. Do not replay committed effects
solely because a checkpoint loads. Games retain responsibility for
consistent entity state, outbox, trigger occupancy and save transactions.
Regression source covers corruption, invalid definition, absent providers,
old-plan invalidation and fresh lease installation; not yet executed.
