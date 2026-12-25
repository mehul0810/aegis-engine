# ADR 0268: Match opaque motion to the snapshot depth pass

## Problem

At `d7ba251`, the [rig study](0267-snapshot-skin-motion.md) produced
isolated dark pixels on a moving face. Each dark outlier relative to
the native render coincided with absent object motion at that sample.
The earlier projection pass reconstructed a model matrix on the CPU,
fetched indices manually and compared interpolated depth with sampled
depth within 2⁻²⁴. Its rasterization could disagree with the visible
triangles. A flat, front-facing quad missed the defect.

## Decision

Use the snapshot shader library for the motion of opaque rigid, blended
and skinned meshes sent through `SceneSnapshotRenderer.encodeTemporal`.
Use the same indexed triangles, instance layout, transform function and
camera jitter as the color pass. Load the original depth attachment.
Use an equal-depth test with writes disabled. Leave camera motion intact
where the object is hidden. Reproject with the last completed unjittered
camera, pose and vertex streams. The velocity remains previous minus
current in input pixels for valid samples. Apply it before depth reactivity and scaling.

### When the previous point was clipped

An arriving object can be within the 0.0002 projected depth tolerance
of a wall. Zero velocity would then admit the wall as object history.
Both the indexed and caller-supplied motion fragments now send that
lookup offscreen when the previous clip coordinates are nonfinite,
W is at most 10⁻⁶, or Z lies outside [0,W). The far boundary cannot
win a strict depth test against the clear value. The horizontal offset
is the input width rounded to half precision, directed toward the
nearer edge. This lets the depth mask reject individual samples after
jitter without clearing unrelated history or allocating another target.
Camera-only motion is unchanged. MetalFX owns the final use of its inputs.

Run `testTemporalSnapshotRejectsClippedPriorSurfacesWithoutResettingView`
with the bundle below. It brings the same quad to 5 m from behind
the eye, from 5 cm and from 101 m, with a wall at 5.01 m. Each arrival
must reject its prior samples, preserve unchanged wall pixels and reuse
stationary history on the next frame. A control at 11 cm checks valid
projection and newly uncovered wall pixels. Rebuild both optional
artifacts together. ABI 20 bindings are unchanged, but the updated
source and library digests reject stale pairs.

Changing compiler settings alone increased incorrect samples on the
oblique control. Widening the depth tolerance risks applying motion
through nearby occluders. Separate geometry passes still cannot identify
the winning primitive when surfaces have exactly equal depth. Revisit
single-pass velocity output if ownership ambiguity or duplicate geometry
work becomes material. The caller-supplied `RigidDraw` interface retains
its own sampled-depth contract.

The renderer prepares one additional pipeline for a populated HDR mesh
table on a device supporting temporal MetalFX. Direct rendering remains
available if setup fails. A populated temporal view then reports a
resource error. Abandon its frame, invalidate history and use a fresh
frame for direct fallback. The existing 1,024 input instance and two
million visible index ceilings bound the overlay. It uses at most one
draw per moving instance and no new per-pixel storage. Pipeline and
driver overhead remain outside logical mesh bytes.

[Shader ABI 20](0132-snapshot-metal-library-artifact.md#abi-20-indexed-snapshot-motion)
adds the two motion stages. Vertex buffers 0 through 3 hold current
mesh, target, previous mesh and previous target. Buffers 4 and 5 hold
the corresponding instance records and 6 and 7 the raster and prior
camera records. Fragment buffer 0 holds width, height and jitter.

## Reproduction

Run the following on a Mac with MetalFX and the pinned Metal toolchain.
Use a fresh directory for each capture and each precompiled build.

```sh
work=$(mktemp -d)
mkdir -p "$work/Motion.bundle/Geometry"
plutil -create xml1 "$work/Motion.bundle/Info.plist"
plutil -insert CFBundleIdentifier -string org.aegisengine.tests.snapshot-motion "$work/Motion.bundle/Info.plist"
plutil -insert CFBundlePackageType -string BNDL "$work/Motion.bundle/Info.plist"
plutil -insert CFBundleVersion -string 1 "$work/Motion.bundle/Info.plist"
python3 Scripts/snapshot-metallib.py build "$work/Motion.bundle/Geometry/Precompiled"
AEGIS_TEST_SNAPSHOT_BUNDLE="$work/Motion.bundle" swift test --jobs 2 --filter 'SceneSnapshotRendererTests.testTemporalSnapshot|SceneSnapshotRendererTests.testSnapshotSkin|HDRTemporalUpscalePassTests|SceneSnapshotShaderLibraryLoaderTests'
swift build -c release --jobs 2
python3 Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal DemoArgumentsTest.test_snapshot_skin_on_fixed_study
mkdir "$work/linear" "$work/volume"
AEGIS_WEATHER_EVIDENCE_DIR="$work/linear" .build/release/aegis-demo --rig-clip-check --locomotion --course level --study --fixed --snapshot-skin
AEGIS_WEATHER_EVIDENCE_DIR="$work/volume" .build/release/aegis-demo --rig-clip-check --locomotion --course level --study --fixed --snapshot-skin --volume
```

The oblique control moves an angled quad by 25 cm with a pitched camera
and alternating subpixel jitter. Check both motion axes at every sample
within 0.05 input pixels using the raster depth and camera intrinsics.
Compare source and required-library rigid color, depth and velocity
readbacks byte for byte. The skin initializer uses source compilation.

The rig check retains the cut, hold, fallback and recovery controls of
ADR 0267. With temporal support it also compares both 1280 × 720 outputs
against direct renders at that size. These are separate from the existing
640 × 360 input parity check. Native rendering follows the history checks
because an intervening direct pose invalidates the deformation history.
The lab reuses the readback buffer and adds a 1280 × 720 HDR color and
depth pair (11,059,200 logical bytes) plus two temporary display images.

Require zero mismatches between lit input and motion above 0.05 pixels
on the 72-to-96 jump against black. In the tone-mapped images, inspect
x in [716,752) at 72 and [670,706) at 96, y in [234,262) from the top.
Require at least 200 native pixels above 48 in encoded Rec. 709 luma
per region. Reject any output pixel at least 48 codes below the darkest
native luma in its 3 × 3 neighborhood. The report includes the counts.
An unsupported temporal scaler skips the comparisons and retains the
direct 640 × 360 check. These thresholds apply only to this study.

## Local measurements

Apple M1 Max, macOS 27.0.1 build 26A434, Xcode 27.0 build 27A266a,
Swift 6.4 and Metal 32023.921. Two clean macOS 14 library builds matched.
The required-library and source runs of the oblique rigid test produced
identical input color, depth and motion. The skinned control went from
47 failing samples before the fix to zero.

At tick 96, the release results were as follows. The error columns give
the mean and 95th percentile of per-pixel mean absolute RGB differences
in 8-bit display codes. Use the union of both nonblack native silhouettes
to keep empty background from dominating the comparison.

| Skin | Motion pixels before and after | Dark outliers before and after | Mean before and after | p95 before and after |
| --- | --- | --- | --- | --- |
| Linear | 3,538 → 3,964 | 28 → 0 | 3.031 → 2.794 | 17.00 → 15.67 |
| Rigid dual quaternion | 3,587 → 3,976 | 34 → 0 | 3.065 → 2.803 | 17.67 → 15.67 |

Vacated-background mean error increased from 0.0200 to 0.0207 codes
for linear and 0.0219 to 0.0226 for rigid dual quaternions. Its p95
remained zero. The local guardrail limited increases in mean and p95
to 0.5 and 2 codes respectively on both the union and vacated pixels.
For each skin type the number of reconstructed pixels differing by
more than three codes between debug and release fell from 273 and 277
respectively to zero. The native dual-quaternion reference itself
differed by four codes at one pixel between build configurations.

This is an offscreen diagnostic figure on a black background. The native
raster is a matched comparison, with its own sampling error. It does
not establish fine facial detail, consecutive moving-camera stability,
disocclusion quality in a populated scene, display timing or multi-device
qualification. Keep [issue 10](https://github.com/mehul0810/aegis-engine/issues/10)
open for the representative route and hardware checks.
