# ADR 0033 — Track native frames through shutdown

The native driver limits in-flight work to three frames. Track each slot from reservation through
submission and Metal completion. Closing admission abandons reservations, including frames interrupted by
a synchronous host callback. An already submitted command keeps its slot until its completion handler runs.
The handler retains the small tracker for that driver. A later session uses its own tracker.

Use one lock for the three reusable slots and ticket serials. The native driver never waits for a free slot
or blocks for GPU completion during shutdown. Metal manages in-flight command resources. The tracker does
not provide global admission control, resource residency or a GPU drain across host sessions.

Tests exercise capacity, abandoned reservations, duplicate completion, and stale tickets after slot reuse.
The physical Metal regression waits on a shared event, closes admission with a command outstanding, and
then releases the event to verify completion and check its buffer output.
