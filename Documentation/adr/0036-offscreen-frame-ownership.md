# ADR 0036 — Dedicated offscreen storage across submitted frames

The serial benchmark can use one checked target set because it waits before every reuse. For a bounded
overlap test, allocate up to three dedicated target sets against a checked aggregate byte budget. A
ticket reserves one set and can submit one retaining command on the owning queue. A completed capture
remains associated with its ticket until the caller releases it. Early release retires the slot until
the GPU reaches a terminal command status.

The package API is confined to a single executor. The caller encodes into the acquired bindings, uses
the same command for all passes and readback, and stops accessing the resources when releasing a ticket.
There is no waiting on acquisition, implicit heap aliasing, cross-queue scheduling, or native drawable
integration.

The Metal regression checks wrong-queue rejection, aggregate budget, retirement and stale tickets.
The CLI gates the first of two street commands, captures both views, and compares pixels after slot reuse.
