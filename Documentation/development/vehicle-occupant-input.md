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
simulation executor. This check does not introduce a seat generation token:
discard queued inputs whenever control is handed over (including the same
driver reentering). Braking is an applied tyre command, not a guarantee of
stopping distance; airborne or low-grip wheels cannot stop a vehicle by
themselves. Existing seat entry/exit geometry and wheel limits are unchanged.

Regression source tests empty and stale control, current seated input loss,
and comparison with the existing disconnected policy. Compiled execution,
vehicle handling envelope, repeated seat transfer/reconnect, physical road
tests and integrated multi-car workload remain outstanding.
