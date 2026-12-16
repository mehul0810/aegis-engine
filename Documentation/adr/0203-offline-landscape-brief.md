# ADR 0203: Bake regional art direction into an optional Metal library

A game author or coding agent translates a scene request into a short JSON
brief. The game owns the reference images, placement, scene geometry, lighting
inputs and compiled asset. The engine owns the profile vocabulary, blending,
cloud field, terrain response and weathering. This is an offline path for
existing Metal games. No service, image input or runtime model is required.

## From a prompt to a playable view

For a request such as “make a cloudy mountain region with terraced foothills”,
inspect the game's ground and water scales, locate mountains and fields in its
local coordinate system, then write a game-owned brief like this one.

```json
{
  "version": 1,
  "cloud": 0.72,
  "snowLine": 680,
  "zones": [
    {"center":[300,-900], "radii":[900,620], "profile":"alpine"},
    {"center":[100,-210], "radii":[650,380], "profile":"farmland"}
  ]
}
```

Run `python3 Scripts/cook_landscape.py BRIEF.json Landscape.metal` from AEGIS.
Review the generated source and include it before the consumer's shader.
Keep it in the trusted bundle. Never compile arbitrary player input.
A malformed recipe preserves the last generated file. Compile the new file and
test it before replacing a shipped asset. Rebuild after changing the recipe.

Cloud amount is 0–1. Heights and ellipse coordinates are local metres. Version
1 accepts 1–16 zones per brief within 16 KiB. Use a separate local origin per
brief when necessary. Profiles include alpine, farmland, wetland, coastal,
industrial and old-town. Custom profiles specify four unit weights in order
for cover, cultivation, weathering and snow. Blends fade to zero outside
ellipses and normalize overlaps above unit weight.

Use aegis_land::field at world XZ for both near and distant geometry. Supply
linear RGB, position, upward normal component and pixel footprint in metres
to terrain. Supply a normalized normal to patina. Evaluate screen derivatives
before divergent flow. Use sky for background and reflected rays, deck for
sun visibility, with shared seconds, sun direction and storm factor. The
procedural deck approximates one cloud layer. It has no multiple scattering.

Check repeated bakes, invalid inputs, all zone boundaries, moving cameras,
disabled controls, worst sector, GPU time and native presentation separately.
If the reference calls for bridges, people or buildings, inspect the game
asset inventory and author missing content. The compiler cannot infer those
meshes from a photograph. Keep unsupported features explicit.

## Optional calibration

On macOS, add `--pair reference.jpg ungraded.png` once per comparable daylight
view to the cook command. Use 1–16 pairs of trusted, opaque local PNG/JPEG
files, up to 16 MiB and 16 megapixels per image. Use an ungraded baseline for
each fit to avoid feedback. Omit maps, labels, night views and contact sheets.
The fitter decodes in sRGB, calculates linear luminance and uses the middle
90 percent in log space to estimate contrast and median exposure. It stores
no images. This is a rough tonal comparison across views, not a geometry score.

To reproduce a fit without the inputs, run `swift Scripts/fit-landscape.swift
reference.jpg ungraded.png` with the same sequence of positional pairs and
store the resulting object as the brief's optional daylight field. A pair list
overrides this field. The contrast limit is 0.8–1.52, offsetEV is −0.65 to
0.45 and pivot is 0.04–0.5. Hitting the limits warrants lighting review.
Apply daylight once to linear scene radiance after aerial perspective,
before sRGB encoding. Keep gameplay UI outside this operation. The glazing
helper consumes linear base and reflected sky, planar coordinates in metres,
pixel footprint, normal-view cosine and dusk. It approximates window bays.
