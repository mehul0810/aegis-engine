# Technique discovery hardware query: M1 Max

**Run date:** 2026-12-06  
**Engine revision:** `3280f70523b3961a42a8c6c9e29561fbbe33c5b7`  
**Host:** physical Apple M1 Max, 32 GB unified memory, macOS 27.0.1

The release demo was built from the recorded revision and queried directly on the
host. The schema-v2 hardware report returned the Apple M1 Max device, Metal
families `apple7`, `metal3`, and `metal4`; ray tracing; MetalFX spatial and
temporal support; Metal 4 MetalFX spatial and temporal support; a 26,800,603,136
byte recommended working set; a 20,100,448,256 byte maximum buffer; and a nominal
thermal state. The attached display reported 3456 × 2234 at 120 Hz.

The opt-in Metal 4 diagnostic returned `passed` with available SDK, OS, device,
and command queue, supported Metal 4 family, passed explicit residency and
shared-event completion, and a 4096-byte GPU readback match. Its scope is one
4 KiB fill. The report explicitly retains `qualification: not_qualified`.

On this host, all four `NativeHardwareReportTests` passed and
`Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal` passed
all 15 cases. The full Swift suite passed 301 tests; the release build completed.

This proves only that the adapter queried these facts and the bounded diagnostic
completed on this M1 Max. It does not show that the shared selector is wired to
rendering or residency decisions, qualify a rendering technique, establish
performance, or cover a base M1. The contract remains experimental; base-M1
verification and subsystem integration remain open under issue #132.
