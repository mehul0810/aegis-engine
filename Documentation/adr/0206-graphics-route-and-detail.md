# ADR 0206: Separate graphics qualification from frame feedback

A backend change can require different queues, pipelines, lifetimes and
resource bindings. Make this decision at a drained boundary. A GPU-only
NativeHardwareReport query can establish device support without a window.
It cannot establish a working Metal 4 queue. For that, use the report's
device-bound diagnostic. Keep the default backend under ADR 0151.

GraphicsRoute.select ranks only implemented, resource-ready candidates with
matching engine, workload and hardware evidence. The caller must first
qualify measurements against visual, memory and presentation budgets, using
the existing profile advisor where applicable. Compare gains in the same
units relative to baseline. A tie favors lower cost. With no eligible gain,
retain native. The selector does not create a queue, authorize rollout or
validate the provenance of caller-supplied measurements.

Within a serial experiment, AdaptiveResolution first varies internal pixel
count. AdaptiveDetail reduces optional shading one tier after four consecutive
misses at the resolution floor. Sustained pressure requests the constrained
tier immediately. Require 30 consecutive samples below 65% of budget before
restoring one tier, and restore detail before raising resolution. Missing
timing interrupts streaks. Start fresh on resize and keep monitoring pressure
even if scaler allocation fails. Gameplay, physics and collision are invariant.

StaticClipBounds is an independent CPU optimization for static world-space
geometry. Use actual vertex bounds and each pass's own transform. Do not use
unexpanded bounds for displaced geometry. Compare enabled and disabled color,
reflection and depth consumers on identical cameras before broader adoption.
