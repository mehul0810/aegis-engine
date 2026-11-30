# ADR 0032 — Synchronous runtime session ownership

The native street window and presentation probe use the same driver setup. Previously the host stored the
driver directly and the two exits handled resource detachment differently. A Core session now owns one driver
through explicit starting, running and stopping phases. Throwing startup returns to idle. Duplicate startup
fails before invoking the factory and teardown executes once per successful start.

Core owns the transition and reference. The platform supplies resource-specific setup and cleanup, pauses the
view and disconnects delegates and callbacks on exit. This contract is synchronous and confined to the
caller's executor. The app loop, factory rollback of partial work and GPU command lifetime stay with their
existing owners. A session does not drain GPU work.

Unit tests check failed startup, reentrancy, duplicate operations and reference release. The native factory
test repeats startup, submits matched offscreen frames and checks that the host relinquishes its renderer each
time. AppKit loop restart, in-flight shutdown and long-duration memory evidence remain separate.
