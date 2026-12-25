# Complete resource admission sets (#4, #127)

Reserve all simultaneously live charges with ResourceResidencyBudget.admitBatch
before allocating a compound generation. This uses the existing phase ledger
lock and validates the entire set against phase, aggregate logical and
estimated-byte, and live-lease limits before publishing any lease. A rejected
set leaves high-water readings unchanged; those counters represent admitted
resources, not failed tentative partial reservations. At most 256 records
may be requested at once. Leases are independent, in request order, and
still use existing cancellation/retirement/release semantics. Already live
overlap remains charged. No system measurements are added to estimates.

SkinDeformationPass now reserves its full resident slot generation and
immutable upload scratch together before creating any Metal resources.
Staging must remain charged through uploads. Allocation failure drops its
local leases; old resident resources are untouched. This does not establish
actual allocation sizes or complete owner coverage. Existing phase ledger
and rendering tests remain applicable. New regression source covers
aggregate and phase rejection, counter overflow, hard record count, true
high-water and cancellation behavior. Tests/builds not run in this draft.
Physical fragmented allocation, pressure recovery, all owner coverage and
independent consumer measurements remain open under #4 and #127.
