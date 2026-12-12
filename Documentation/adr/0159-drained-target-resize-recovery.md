# ADR 0159: Recover drained target resize after overlap denial

## Context

An opt-in [shared working set](0154-generic-host-working-set.md) may fit either
render-target generation independently but reject their overlap. Keeping the
old target indefinitely then prevents the requested size from being allocated,
even after every GPU command has completed.

## Decision

For a configured shared working set, the generic snapshot host first attempts
normal overlapping replacement. On a target-residency denial, it considers one
additional attempt only after frame submissions drain. Before dropping the host's
old target, the failed allocation has already validated the extent, texture formats
and per-generation cap. Its existing graph allocator reports the planned heap and
any larger device-reconciled size before each reservation. The host checks the
largest reported size against the target and shared budgets after subtracting the
old generation. The new allocation reconciles device-reported heap size again and
remains authoritative.

The host declines recovery when another owner retains the target set. If recovery
is eligible, the host releases its own target reference, then attempts the new
extent once. Independently retained textures, pass descriptors and heaps keep
their original reservations. A concurrent admission or a driver's heap rounding
may still cause the retry to fail. The host tries once to recreate the old extent.
That restoration may fail too, including when another owner retains only a texture
or when the device cannot allocate either heap. Existing retry backoff still applies.
No in-flight command or other owner's reservation is invalidated. Default hosts
without a shared working set keep the previous behavior.

## Evidence and limits

[Metal tests](../../Tests/Rendering/NativeSnapshotWorkingSetTests.swift) check
budget denial before drain, retained target handling, resize and resize-back,
impossible extent rejection, and independent texture ownership. These are
windowless physical-device tests where Metal is available. Actual window resize,
severe system memory pressure, and recovery under competing workloads remain
unverified. Planned heap bytes and ledger limits do not measure driver overhead
or process physical footprint.
