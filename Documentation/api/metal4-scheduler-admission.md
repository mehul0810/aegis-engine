# Metal 4 scheduler admission and retirement

The optional Metal 4 scheduler has a nonblocking, irreversible stop-admission
operation. A consumer switching away from a scheduler should stop admission and
observe the coherent status snapshot before releasing/replacing its backend.
Idle slots are discarded immediately. Active slots and command resources retain
their existing completion ownership; callbacks cannot recycle them after the
stop. A failed submission still retires the scheduler, and the status records
failure separately from an intentional stop. A drained status means admission is
closed and active slot count is zero, not proof of presentation or visual parity.

The fallback renderer remains unchanged. Physical Metal 4 device execution,
backend transition integration, image parity, and performance qualification
remain open.
