# Metal 4 scheduler admission and retirement

The optional Metal 4 scheduler has a nonblocking, irreversible stop-admission
operation. A consumer switching away from a scheduler should stop admission and
observe the coherent status snapshot before releasing/replacing its backend.
Idle slots are discarded immediately. Active slots and command resources retain
their existing completion ownership; callbacks cannot recycle them after the
stop. A failed submission still retires the scheduler, and the status records
failure separately from an intentional stop. A drained status means admission is
closed and active slot count is zero, not proof of presentation or visual parity.

The [opaque snapshot pilot](../adr/0291-metal4-snapshot-graph.md) ends
one scheduled graph with Metal 4 feedback instead of a legacy output command.
It preserves the existing renderer as the default. The lab checks readback
parity, timeout retirement and fallback on the tested device. Native display
pacing, production performance and other hardware remain separate gates.
