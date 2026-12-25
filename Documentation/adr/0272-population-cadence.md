# ADR 0272 — Stagger aggregate population updates by slot

Status — experimental local implementation.

An active simulation window can have up to 16 fixed bands covering at most
131,072 slots. Each band chooses an interval of 1–3,600 ticks. The plan
rejects an insufficient worst-case visit grant before running. These are
workload limits for one plan, independent of map extent and world coordinates.

Use the absolute tick and arithmetic strides to find due slots. This removes
the repeated population scan without allocating a timer or queue entry per
actor. The host owns the stable identity map and must carry each identity's
last accepted tick across slot exchanges. Keep collision, critical actions
and other work requiring every tick at interval one. Only use longer
intervals for work that can integrate elapsed time and all due consequences.
The visitor does not roll back caller side effects. A throwing visitor must
discard its staged changes before retrying.

The [population workload](../development/living-world.md#headless-population-scale)
pairs a full scan with this schedule. A separate planner would still be
needed for game-specific spatial prioritization. No default policy changes.
