# ADR 0153: Adapt frame requests to the active host and qualify each configuration separately

## Context

A named Mac and a deployment version cannot describe the display that owns a
window, the active power policy or the work actually completing on that device.
The same Mac can change screens mid-session. We need a useful baseline on the
available hardware for [adaptive execution](https://github.com/mehul0810/aegis-engine/issues/70)
and [frame delivery](https://github.com/mehul0810/aegis-engine/issues/93).

## Decision

Keep the macOS 14 deployment target and existing renderer. Query OS API
availability and actual device support independently. The
[hardware report](../../Sources/Platform/NativeHardwareReport.swift) keeps the
Metal 4 queue unknown until a diagnostic is bound to the same device. Capability
alone cannot qualify a new backend or a reconstruction technique.

Use [adaptive cadence](../../Sources/Platform/NativeFrameCadence.swift) in the
interactive street, sector, rig and snapshot labs. Existing consumer overloads
and recordings remain fixed. Callers can opt into a maximum request of 30, 60
or 120 FPS. Start at up to 60 and check the window's active mode, advertised
maximum, thermal state, power mode and separate process and Metal memory
readings once per second and on screen change. Missing device, screen,
temperature or memory facts select a conservative 30 FPS request. Unknown
active refresh prevents a 120 FPS request. A fallback request cannot guarantee
that the display can deliver it.

Apply lower limits immediately on sampling. For each one-second window count
up to 512 GPU completions and 512 presentations. Compare the slower of CPU
draw setup and GPU execution with the frame budget. Lower one step after two
overloaded or incomplete windows. Raise one step only after four windows with
at least 95% of sampled work within 40% of the current budget and adequate
presentation coverage. Reject sparse or invalid feedback. Screen changes,
resizes and long gaps discard prior headroom. Callbacks retain their own
bounded counters so late work cannot alter a subsequent window.

For a fixed native baseline, use the [current device capture contract](../development/physical-mac-performance-capture.md).
Bind all three runs and the frozen thresholds to the same device, OS, display,
workload, source and build. A digest detects inconsistent declarations and
cannot attest a machine. Keep the named reference profiles available for their
own claims. A result for one configuration cannot qualify another.

## Consequences and validation

A fixed request makes comparisons repeatable but cannot recover from a change
in load. Changing image quality or the simulation rate would also change the
workload. This policy changes scheduling alone. It is separate from
[measured quality advice](0050-measured-quality-advice.md),
[optional memory work](0139-replayable-resource-pressure-policy.md),
[presentation recording](0075-native-presentation-capture.md) and
[pass timing](0076-serial-metal-render-pass-timestamps.md).

[Controller tests](../../Tests/Rendering/NativeFrameCadenceTests.swift)
exercise both feedback directions, context changes, incomplete timings and
headless fallback. [Capture tests](../../Scripts/test-report-physical-mac-captures.py)
exercise the independent physical profiles with generated data. Revisit
the thresholds after matched visible runs on an independently pinned
consumer, including screen changes, saturation, thermal recovery and
latency. The current 60 Hz replay fixture and offscreen results cannot
establish sustained displayed performance.
