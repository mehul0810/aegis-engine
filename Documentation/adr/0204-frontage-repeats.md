# ADR 0204: Bake repeated façade components offline

For bounded decorative assemblies, AEGIS expands game-authored repeat runs
into local box instances. The consumer supplies placement, solid geometry,
material bindings, clearance checks and fallback. No generation runs per
frame. Collision and openings stay with the game.

Run `python3 Scripts/cook_frontage.py brief.json frontage.json`. Version 1
takes up to 32 KiB, one unsigned 32-bit seed and 1–16 named modules.
Each run specifies a count, first centre, pitch, box dimensions in millimetres
and a list of material slot choices. For example, three vertical bars fit
between shared rails as follows.

```json
{"version":1,"seed":7,"modules":{"bars":[
  [3,[-400,500,0],[400,0,0],[30,1000,30],[0,1]]
]}}
```

Each module allows at most 64 runs and 128 boxes. A run allows 1–64 boxes
and 1–16 choices in slots 0–15. Each local centre and pitch component stays
within ±64,000 mm. Each dimension is 1–64,000 mm. These constraints apply
to individual parts only. The generator selects a slot using the first four
big-endian bytes of SHA-256 over seed/module/run/instance modulo choice
count. Indices start at zero. Reordering independent modules preserves their
instances. Each output row stores centre XYZ, dimensions XYZ and slot.
The source digest covers the original bytes including whitespace.

The offline tool validates before atomic replacement. The receiving game
must still check local extents, slots, input size and compiled geometry
budgets. Failures in optional decoration must preserve the building shell.
Run `python3 -B Scripts/test-cook-frontage.py` and compare two independent
cooks before checking rendered views and clearance. The landscape helper
wall_finish takes linear RGB plus perceptual roughness and returns the same
channels after applying surface deposits and rain response.
