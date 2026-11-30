# ADR 0038 — Use the frame plan in the native SDR and HDR paths

The native host consumes the same ordered scene and tone-map pass description as the offscreen
benchmark. Existing callers default to direct SDR. `NativeStreetColorPath.linearHDRToSDR` and the
lab flag `--hdr-resolve` add an RGBA16Float scene followed by the reference SDR resolve. The OS
still receives a BGRA8 sRGB drawable.

Allocate at most one private intermediate per native submission slot. The checked logical limit is
64 MiB per slot and 192 MiB for all three slots. The limit includes the 3840 × 2160 reference
target and applies only to the lab's HDR intermediates. Oversized or unavailable targets cause
encoding to skip instead of switching the requested path. A free slot releases its old-size
texture before allocating the new one, while submitted commands retain their textures.

Tests compare native planner output to serial SDR and HDR readbacks and check budget and resize
behavior. The background smoke entry exercises actual drawable presentation. Visible interactive
resize, calibrated exposure, display HDR, and sustained frame pacing are separate gates.
