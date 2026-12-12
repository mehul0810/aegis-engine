# ADR 0149: Sample macOS pressure alongside residency estimates

## Context

[Issue #4](https://github.com/mehul0810/aegis-engine/issues/4) needs a native
source for the [Core policy](0139-replayable-resource-pressure-policy.md).
A pressure event can arrive between host updates. Responding from the callback
would couple OS delivery to rendering, eviction and sector ownership.

## Decision

A host can create one [NativeResourcePressureMonitor](../../Sources/Platform/NativeResourcePressureMonitor.swift)
for a budget and a policy configuration with matching limits and system pressure
enabled. The monitor owns a Dispatch memory pressure source and its policy
history. No source starts unless the caller opts in.

The callback records only the latest level and the highest level since the
previous sample. A combined event uses its strongest flag. Separate critical and
normal events before one sample yield critical first, then normal on the next
sample. Until a known event arrives, the policy receives missing telemetry.
Optional loading can therefore stay deferred indefinitely on a quiet system.
Do not use optional requests for content needed to make progress.

Call `sample()` from one serial control path at the desired policy cadence.
It samples the ledger and monotonic clock, without polling the OS for process
or Metal counters. The host must supply fresh measurements if those signals
are configured. A normal event cannot override a high ledger estimate.
The host chooses how to act on decisions, for example with the
[optional sector update](0148-optional-sector-pressure.md).

```swift
guard let decision = monitor.sample() else { return }
try await stream.update(required: visible, optional: prefetch, pressure: decision)
```

Keep the monitor alive for the session. Stop it when the owner shuts down.
Stop is permanent and repeated calls are safe. Subsequent samples return nil.
A monitor going out of scope also cancels its source.

## Evidence and limits

[Tests](../../Tests/Rendering/NativeResourcePressureMonitorTests.swift) check
real source registration, cancellation and owner release. Injected events
exercise missing input, a transient critical event, bounded optional eviction,
recovery, ledger pressure and concurrent shutdown. These checks do not
establish actual system pressure delivery, physical memory recovery or GPU
eviction. The native route and existing default callers remain unchanged.
