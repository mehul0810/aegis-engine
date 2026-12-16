# ADR 0202: Bounded surface recipes and reference measurements

Share an opt-in opaque finish across renderer clients. A version 1 JSON
recipe stores linear base and deposit RGB plus perceptual roughness in each
fourth channel. Coverage is unitless, relief is in metres, repeats are per
metre and wetRoughness is the saturated film finish. Loading accepts at most
4096 bytes per regular file and 32 ordered slots. Replace the set only after
every file validates, between frames. The owner resets history on revision
change. No watcher or network access is required.

The Metal helpers blend squared widths, convert height derivatives to
bounded normal changes and approximate light from a rectangular opening.
Local mist integrates a finite radial density. Film decay and loaded wind
bend are analytic responses. These helpers neither solve light transport
nor move water between cells. Use local coordinates near the subject.

Use the route comparator's --measure mode for image diagnostics and
--replay for exact decoded pixel equality. Preserve separate byte checks,
human reference review and authoritative simulation comparisons. The
Blender lathe helper tessellates a profile within an explicit triangle
limit. It does not select runtime detail levels.
