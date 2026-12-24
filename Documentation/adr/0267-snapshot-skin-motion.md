# ADR 0267: Preserve skinned motion across opaque snapshot frames

## Context

An actor can change pose without moving its instance transform. Generic
snapshot motion previously had only the transform and an optional blend
between two registered meshes. Baking one mesh per pose loses continuous
motion when the mesh changes. A buffer borrowed from an unrelated skinning
queue can be overwritten while a frame still needs it.

## Decision

Opt in through the source-based `SceneSnapshotRenderer` initializer taking
`staticMeshes`, `skinIdentifier` and a `SkinBinding`. The binding supplies the
mesh, joint layout, weights and ordered index stream. Use a unique identifier
and one visible instance. The ordinary initializer and required precompiled
library path are unchanged. No snapshot or asset format changes.

For a serial full-detail view, pass the current `Skeleton.Pose` as
`skinPose` to `encodeTemporal` or to the direct `encode` overload. Use the
same frame, targets and scaler rules as for opaque temporal snapshots.
Wait for completion before the next pose. Recreate the scaler after
abandoning its command. Use the direct path when temporal reconstruction
is unavailable or deliberately bypassed. Call `invalidateHistory()` on
the scaler when skipping work. Never submit a failed encode.

The existing GPU deformation pass runs once on the frame's own command.
Its current 48-byte vertex stream and separate tangents supply raster
color and depth. Motion reads those positions and the previous completed
positions with the same topology. Both slots stay busy through submission.
The frame owns its command, so dropping an unsubmitted frame releases
target reservations even if the renderer stays idle.

Each successful deformation creates an identity token. The scaler retains
the token alongside the snapshot placements. Previous positions are
eligible only if the renderer's most recent generation matches that
token, completed successfully and passes the existing frame, entity,
view, camera-cut and origin checks. An intervening direct pose replaces
the generation. A failed temporal admission consumes its prior history.
Re-entry starts with current color and zero velocity.

## Bounds and tradeoffs

The opt-in pass supports one mesh with at most 4,096 vertices and 256
joints. It accepts linear skinning or rigid dual quaternions. The renderer
budget includes the bind mesh, immutable skin inputs and both output slots.
An optional shared ledger charges the renderer and skin separately and
accounts for the temporary skin upload. Scaler, target and diagnostic
readback allocations require separate budgets.

Before GPU dispatch the palette must conservatively fit the mesh-local
position bound used by snapshot scale validation. Linear skinning bounds
the transformed rest box for each joint. Rigid skinning uses the rest
radius plus eight times the largest dual quaternion component-vector
length. The dominant weight is at least one quarter and hemisphere
correction makes other projections nonnegative. Both tests reserve one
metre of rounding margin inside 1,024 metres. They can reject otherwise
valid poses. This limit applies to local mesh data only.

This path deliberately excludes mesh LOD changes, frustum selection,
simultaneous poses, runtime topology replacement, transparency and
overlapping pose submissions. Revisit the serial choice with measured
frame costs and explicit reader retirement before allowing more slots.

## Verification

Run the following in the checkout with Metal available.

```sh
swift test --jobs 2 --filter 'SceneSnapshotRendererTests.testSnapshotSkin|SceneSnapshotRendererTests.testTemporalSnapshot'
swift build -c release --jobs 2
.build/release/aegis-demo --rig-clip-check --locomotion --course level --study --fixed --snapshot-skin
.build/release/aegis-demo --rig-clip-check --locomotion --course level --study --fixed --snapshot-skin --volume
```

The analytic quad test stretches one edge at fixed depth. Four pixel
locations cover varying material weights and a newly occupied edge.
Color and depth coverage must agree. Motion must match the unjittered
projection within 0.05 input pixels per axis. Controls include hold,
reverse, a foreground wall, duplicate instances, a foreign skeleton,
native fallback, cut and recovery. Resource controls cover one byte
below the required budget, an extreme finite translation, abandonment,
an outstanding GPU wait and final release.

The rig command renders the original diagnostic figure at ticks 72 and
96 with the same camera and placement. At least 100 input pixels must
change. When MetalFX temporal is supported the seven measured frames
are initial, movement, hold, cut, movement, reset after a native draw,
and movement. Require at least 20 pixels above 0.05 input pixels on
movement and zero on holds and resets. The direct 640 × 360 fallback
must exactly match the corresponding pre-reconstruction HDR input.
An unsupported scaler reports only direct rendering. For inspection set
`AEGIS_WEATHER_EVIDENCE_DIR` to a fresh private directory per invocation.
The lab writes two tone-mapped input PNGs and, when available, two
1280 × 720 reconstructed PNGs. [ADR 0268](0268-snapshot-motion-depth.md)
adds matching native-resolution frames and a motion coverage check.

On M1 Max with macOS 27.0.1, two runs of the same release executable
produced identical PNGs. Tick 96 showed dark speckles around the face in
both reconstructed views. Comparing debug and release at tick 96, the
tone-mapped input differed by one 8-bit step in one pixel for linear
skinning and matched for rigid dual quaternions. In the reconstructed
images, 273 and 277 pixels respectively differed by more than three
steps in at least one RGB channel. Investigate this difference against
a matched high-resolution reference before judging quality.

This establishes an offscreen motion control. Reconstructed image error,
ghosting, photorealistic appearance, moving gameplay, presentation
cadence and independent device tiers remain open under
[#10](https://github.com/mehul0810/aegis-engine/issues/10).
