# ADR 0210: Recycle Metal 4 storage after aggregate completion

Extend ADR 0209 with exclusive, lazily populated scheduler slots. A slot
retains at most 16 command allocators and four constant buffers (two 8 MiB
depth buffers and two 16 MiB HDR buffers). The maximum retained constant
capacity is 48 MiB per slot, 96 MiB for two slots. Allocator backing memory,
driver alignment, textures and temporary buffers are separate costs.
Additional scene passes allocate transient constants within the existing
16-submission limit. Failed encoding attempts also consume one of the
16 allocator checkouts for that frame. Unscheduled passes are unchanged.

The scheduler returns a slot only after all callbacks and the final output
have completed successfully. A dropped unfinished frame drains submitted
work before the slot becomes available. Abandoning a finished output or a
GPU error retires the scheduler and prevents further checkout. A stale pass
cannot access its former slot. Reset each allocator only at its next use.
Use the existing one-executor contract for encoding and refuse nested passes.

The GPU regression holds the final command behind an event, verifies refusal
at the admission limit, then checks allocator and constant reuse, changed HDR
readback and stale-pass rejection over three generations. These checks do not
establish a performance gain or a lower peak memory footprint.
