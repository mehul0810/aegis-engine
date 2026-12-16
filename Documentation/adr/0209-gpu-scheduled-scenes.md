# ADR 0209: Schedule bounded scenes across Metal queues

Keep the serial renderer from ADR 0208 for comparison and leave default
selection unchanged. For opt-in scenes, admit at most two independent
frames on one encoding executor. Use one for temporal history unless the
consumer can safely overlap history access. Refuse excess work without
blocking. Limit each frame to 16 intermediate submissions.

Prepare ordinary commands before dependent encoding. Producers signal
a distinct event per submission. Metal 4 waits and signals on its queue.
A scheduled scene or spatial pass returns before GPU completion. Finish
the prepared output and commit it, then present only after aggregate
success. Earlier work may fail even when the final command completes.
Retire on failure, drain retained inputs and recover with fresh targets.
The caller must keep mutable inputs separate until all callbacks finish.
Use the bounded CPU wait only for tests or readback.

These events preserve dependencies and allow the CPU to encode ahead.
They do not demonstrate simultaneous GPU execution or display cadence.
Compare identical workloads, including the cost of final completion.
