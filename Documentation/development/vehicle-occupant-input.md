# Occupant-aware vehicle input (#76)

VehicleController.applyOccupantInput is an opt-in connection between the
existing PhysicsWorld seat ownership and four-wheel controller. Submit the
expected current driver handle and one fresh input. Commands for occupants
who no longer own the seat, or drive commands for an empty seat, fail before
wheel preparation or impulses. Nil input uses WheelDrivetrain.Input.disconnected
(full braking, no throttle and centered steering) when seat ownership matches.
This preserves existing direct and batched controller APIs for game-autonomous
vehicles.

Serialize the complete tick and seat transitions on the existing game-owned
simulation executor. The immediate driver-handle overload still requires callers to discard
queued commands on each handoff (including same-driver reentry). Braking is an applied tyre command, not a guarantee of
stopping distance; airborne or low-grip wheels cannot stop a vehicle by
themselves. Existing seat entry/exit geometry and wheel limits are unchanged.

Regression source tests empty and stale control, current seated input loss,
and comparison with the existing disconnected policy. Compiled execution,
vehicle handling envelope, repeated seat transfer/reconnect, physical road
tests and integrated multi-car workload remain outstanding.


For queued commands use `PhysicsWorld.vehicleSeatLease(of:)` after a
successful admission and pass that opaque lease to the
`expectedLease:` overload. The serial per-world admission counter never
wraps and increases only after successful suspension of the standing
controller. Successful exit discards the lease; a failed exit retains it.
Chassis/character handles scope a lease to the actual world, while the
admission counter distinguishes reentry by that same driver. Old commands
fail before wheel preparation/impulse submission. Keep the existing
single simulation executor for the complete tick and transitions; the
lease is not a replacement for scheduling or atomic multistep execution.
Regression source exercises same-driver reentry, blocked exit, stale
commands, and valid disconnected input; compilation and qualification
remain deferred.
