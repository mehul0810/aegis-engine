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

For filtered land and water interaction, pass linear RGB and perceptual
roughness as a float4 to `aegis_land::terrain_surface`. The remaining arguments
are local XYZ in metres, a unit normal, `abs(dfdx(position))+abs(dfdy(position))`
in metres per pixel, the field weights, water elevation and wetness in [0,1].
Compute the derivatives before clipping tiles. The function returns the same
four channels and preserves the input material on invalid spatial data.
It does not move the terrain or change collision. The original `terrain`
entry point remains available.

For forward perspective depth with near-equal clip Z and W, call
`project_forward(viewProjection, homogeneousPosition)` in both the colour
and matching depth passes. The helper computes the difference of the Z
and W rows before transforming the point. Orthographic maps use the ordinary
matrix product. Reversed depth requires its own projection path. This
reduces cancellation when placing layers on distant facades and does not
recover precision already lost in the inputs.

For water normals, `wind_chop(xz, seconds, pixelWidth)` returns two filtered
slope components. Use the length of the horizontal footprint for pixelWidth.
Add the slopes to any broad swell before normalizing. `cloud_uv` uses a
curved projection for a normalized sky ray and an eye below the deck.
Use the same local origin and clock for the visible sky, reflections and
sun visibility. This finite projection is an artistic approximation.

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

## Filtered weathering and a static skyline

The opt-in landscape cook also supplies a small set of surface functions.
`weathered_render` takes linear base colour and roughness, a packed detail
sample (B pigment, A roughness), local coordinates in metres, metres per
pixel, age and wetness. RG is free for the caller's normal slopes. Invalid
footprints or samples preserve the base material. `stripe_coverage` integrates
a periodic pattern over a pixel. Phase and span use cycles and duty is the
covered fraction. Unresolved patterns converge to their mean.

An optional, game-built 2D texture holds linear RGB reflectance and elevation
in A. Reserve transparent black for open sky. Decode height as
`heights.x + A * heights.y` in metres. Map world XZ to normalized texture
coordinates with `xz * xzToUV.zw + xzToUV.xy`. The helpers sample level zero.
The consumer supplies the bounds, budgets, texel size and fallback.

`roof_probe` estimates a single obstruction. `roof_irradiance` samples four
directions to approximate bounced colour and remaining sky fraction.
`roof_visibility` takes five steps towards a normalized sun direction.
Use `roof_transition` on orthographic shadow clip coordinates to blend into
that estimate at the edges of local shadow coverage. Keep the local path if
the field is unavailable. A single height per texel cannot resolve overhangs,
moving occluders or room interiors. No new renderer default is implied.

## Cooking opaque surface tiles

For artwork with consistent scale, lighting and edge alignment, run the
following from the engine checkout, writing to a disposable staging directory.

```sh
swiftc -O Scripts/cook-surface.swift -o "$stage/cook-surface"
"$stage/cook-surface" "$art" pigment "$stage/colour.rgba"
"$stage/cook-surface" "$art" relief "$stage/detail.rgba"
python3 -B Scripts/test-cook-surface.py
```

Use one trusted upright, square, 8-bit PNG with no alpha channel, 512 to
4096 pixels per edge and at most 16 MiB. ImageIO decodes on macOS. The
cook preflights the file and dimensions, rejects transparent inputs before
resizing and replaces each output atomically. Keep both results together
and switch consumers only after checking both. A failed second call does
not roll back a successful first call. Keep source images in the game.

Load the 1024 × 1024 RGBA8 pigment as sRGB and the 512 × 512 RGBA8 detail
map as linear data with mipmaps. Both have a top-left origin. In detail,
RG encode signed slopes with byte 128 as flat, B is remaining local light
and A is matte roughness. These are estimates from tone variations. A dark
paint mark may be misread as a recess. Independently measured normal and
roughness maps remain preferable where available.

Pass the same UV coordinates and their screen-space derivatives to
`sample_relief`. Apply `relief_normal` using the normal and the unit directions
of increasing U and V. The caller chooses physical repeat, filtering range,
wetness and working-set admission. This pair uses a different channel
layout from `weathered_render`. Each full pair needs 6,990,504 logical bytes
with mipmaps, before device alignment and upload overhead.

## Layered outdoor light and surface response

The cooker appends LandscapeExposure.metal.in and LandscapeGeology.metal.in
to the existing library before substituting the brief. Keep all three
templates beside the cooker. Existing terrain calls keep their semantics.

Use a common local metre frame for lighting and materials. Supply finite
coordinates, unit normals and sun directions, linear RGB and normalized
weather factors. Compute abs(dfdx(p)) + abs(dfdy(p)) before divergent flow.
Pass its length for a scalar footprint. Treat the near and distant meshes
as two resolutions of the same surface.

- Feed the diffuse sky and reflected ground light into street_irradiance
  with two roof_irradiance samples. Reuse the horizon sample for both
  inputs on reduced tiers. This is a static, single-return approximation.
  The height field cannot represent an open underpass.
- Apply cloud_column to the same deck sample and projected UV for sky
  and receivers. Its outputs are beam transmission and a forward rim
  weight. Use aerial for the colour of distant air. The caller integrates
  optical depth along the view ray.
- contour_ground returns linear pigment, roughness and a perturbed normal.
  Supply a terrace rise of at least 0.1 m and the local water elevation.
  Invalid rise or footprint preserves the incoming finish. The economy
  path omits small fractures and foliage. Neither path changes collision.
- surf_detail returns two wave slopes and a foam fraction. Supply distance
  to the bed in metres, stream and cascade masks, time in seconds, pixel
  span and filtered foam noise. A negative footprint gives zero response.
- patched_surface and film_return keep substrate wear and reflected light
  separate. Supply the reflected radiance from the consumer. leaf_cluster
  shades near and distant foliage with filtered, world-anchored variation.

Run the CPU cooker checks and compile a prefix from a trusted local brief.
Only run the response probe on trusted Metal source. It compiles and runs
code on the local GPU. Its 64 samples check relative responses and failure
controls. Exit 77 means no Metal device was available.

```sh
python3 -B Scripts/test-cook-landscape.py
python3 -B Scripts/cook_landscape.py BRIEF.json Landscape.metal
swift Scripts/test-landscape-response.swift Landscape.metal
```

The consumer still owns the source-size budget, projected detail tier,
geometry, art, placement, visibility and working-set limits. These controls
provide no renderer qualification or physical presentation measurement.
