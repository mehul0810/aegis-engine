# ADR 0220: Keep authoritative ticks independent of optional simulation detail

## Decision

Keep the active cell tick as the sole owner of entity admission. During that
tick, the caller can use `selectDetail` once to select extra work on resident
actors. The existing optional work plan gates this selection with the same
CPU, pressure and freshness checks used for other optional work. The caller
provides a measured cap on optional evaluations. No byte or body grant follows
from selection.

Every active entity still receives authoritative simulation. Mark extra work
critical for interaction, mission or authority needs. Only optional evaluations
may be skipped. Use stable game IDs across cell transitions, and commit the
last successful detail tick only after the enclosing tick succeeds.

## Consequences

The selection examines one bounded active set and sorts by overdue ticks,
visibility, nearest actual or predicted distance, then ID. Unseen actors are
immediately eligible. The game supplies distances in metres and chooses a
far cadence. Caller-owned history must use the current simulation clock.
Invalid samples and duplicate identities fail the tick. Unbounded churn can
starve optional detail, so required behavior must always stay authoritative.

Run `swift run -c release aegis-demo --snapshot-interaction-check` for a
two-actor cell transition and clip sampling under healthy, expired and
CPU-limited grants alongside optional physics and sector loading. This is
synthetic functional evidence for #131. Crowd timing and physical performance
remain open.
