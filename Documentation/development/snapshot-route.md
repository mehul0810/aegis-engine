# Native snapshot route

Run `swift run aegis-demo --snapshot-route-check` with an unobstructed display.
Use `--snapshot-route-check --offscreen` for the same bounded checks without a window.
This diagnostic uses generated lab geometry. It does not qualify general game content.

## Origin continuity (#71)

At 60 Hz the box moves 0.125 m per tick for 32 ticks. Its identity and absolute
position survive two changes of local frame at a 1e12 m base. Each crossing
rejects a distant origin before switching. Every frame checks the floor ray
within 1 mm and compares all BGRA bytes against the unshifted frame.
Only the window mode requires a positive presentation timestamp for each tick.
Offscreen parity passed on M1 Max. The window was occluded, leaving presentation open.
