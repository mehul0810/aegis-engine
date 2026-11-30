# ADR 0047 — Report queried native hardware capabilities

A game needs hard capabilities, budget hints, and benchmark evidence before
making a quality decision. Keep this point-in-time report in AegisPlatform,
outside Core and outside the frame loop. The native demo exposes it as
`--hardware-report` without constructing a window or changing settings.

The version 1 JSON contains active logical CPU count, installed physical bytes,
OS version, thermal state, and optional GPU and display records. Unknown GPU
or display records are omitted. The display record describes the AppKit main
screen in the CLI. A window consumer can pass its actual screen. Display mode
pixels and advertised maximum cadence are independently queried. Internal
resolution, drawable size, requested cadence, and measured cadence belong
to the actual workload.

GPU fields include the Metal buffer and recommended working-set values,
selected feature families, the ray-tracing API flag, and spatial and temporal
MetalFX support. These flags describe API support. They do not establish hardware
acceleration, frame rate, usable capacity under pressure, or scaler image
quality. Model names are display labels.

Use [Metal GPU family queries](https://developer.apple.com/documentation/metal/mtldevice/supportsfamily(_:)),
[the Metal working-set documentation](https://developer.apple.com/documentation/metal/mtldevice/recommendedmaxworkingsetsize),
[MetalFX device support](https://developer.apple.com/documentation/metalfx/mtlfxtemporalscalerdescriptor/supportsdevice(_:)),
and [Foundation thermal state](https://developer.apple.com/documentation/foundation/processinfo/thermalstate-swift.property)
for field semantics. Add a separate measured quality decision once a game
can supply workload evidence and a declared visual floor.
