# ADR 0152: Share one measured memory decision across optional work

## Context

[Memory accounting](https://github.com/mehul0810/aegis-engine/issues/4)
and [runtime coordination](https://github.com/mehul0810/aegis-engine/issues/127)
meet at the per-sample allowance. Giving two owners the original decision
can authorize each to consume its full optional allowance. The ledger caps
total live charges but does not enforce that per-sample policy.

## Decision

Use the device initializer on
[NativeResourcePressureMonitor](../../Sources/Platform/NativeResourcePressureMonitor.swift)
to opt into process and Metal sampling. Configure at least one measured
threshold. On a serial control path, call `observe()` once per policy interval.
It reads both counters, updates ledger measurements and returns the snapshot
used by the policy. The measurements are sequential, and the snapshot update
is atomic. Do not sum the readings on unified memory. An unavailable reading
clears the current value and preserves its peak. With system events enabled,
an unknown system level still defers optional admission, even on a quiet Mac.
The [original initializer](0149-native-resource-pressure-monitor.md) retains
its caller-supplied measurement behavior.

For multiple optional work owners, call `decision.partition(for:)` once with
up to 32 demands, most important first. Each describes the estimated bytes
of the next whole admission and the next safe trim. Zero means no demand.
Keep required simulation work and active views outside these demands.
Use the corresponding decision once for each owner. Never also apply the
original decision.

[Core](../../Sources/Core/ResourcePressurePolicy.swift) grants admissions
in order and reductions in reverse order. A request too large for the
remaining allowance is skipped. A missing signal cannot create new
allowance. The host owns ordering and accurate estimates. Owners must still
reserve overlap and temporary work in the ledger and protect live resources.
Grants are advice, carry no leases and do not guarantee fairness across
samples. A failed transition needs a new observation before retry.

A stream can revalidate a decision at its application time using
`update(required:optional:pressure:atMonotonicTimeNanoseconds:maximumSampleAgeNanoseconds:retryFailedLoads:)`.
Expired or future-dated decisions cannot admit optional generations. An expired
pressure warning can still trim an eligible optional resident. Required sectors
and already reserved work retain their existing ownership rules. The caller must
use a common monotonic clock for observation and application. The untimed API
still requires the caller to apply a fresh decision.


## Checks and remaining limits

The [pressure policy](0139-replayable-resource-pressure-policy.md) and
[monitor tests](../../Tests/Rendering/NativeResourcePressureMonitorTests.swift)
cover missing readings and recovery. The [policy tests](../../Tests/Unit/ResourcePressurePolicyTests.swift)
exercise conflicting demands, overflow-sized inputs, missing telemetry and
recovery. The [device replay](../../Tests/Rendering/MeasuredPressureReplayTests.swift)
uses a 16 MiB buffer and deliberately low Metal thresholds. Its higher
priority optional sector returns before the optional mesh. The required
sector and visible mesh remain available.

Run the short replay with
`AEGIS_TEST_MEASURED_PRESSURE=1 swift test --filter MeasuredPressureReplayTests`.
Use 180 in place of 1 for the sustained check. Neither produces a system
memory emergency. Cross-subsystem CPU, GPU time, thermal and storage
adaptation, game integration and OS-driven recovery remain open.
