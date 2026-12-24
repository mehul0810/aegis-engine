# ADR 0269: Cast an opaque character's directional shadow from its current pose

## Context

The [storefront walk](../development/skinned-mesh.md#walking-past-the-storefront)
rendered a moving character, including its depth and motion, in front of
evenly lit paving. The snapshot light blockers are boxes. Approximating
limbs with boxes would change the silhouette and could shade the actor
with its own proxy. The street shadow pass has a fixed light and yaw-only
placements. The snapshot camera supports a different sun and full rotations.

## Decision

Use the existing serial [skin path](0267-snapshot-skin-motion.md) with an
optional `SceneSnapshotSkinShadow`. Set `radiusMeters` in 1…8 and a
`centerOffsetMeters` whose components are within that radius. The offset
is in world axes relative to the instance origin. Choose coverage for the
whole animation, including any travel in the joint transforms. A world
rebase still uses the same view-local instance as the color pass.

For example, when the skin and other geometry have already been admitted,
select the posed renderer during setup.

```swift
if let window = SceneSnapshotSkinShadow(radiusMeters: 2, centerOffsetMeters: [0, 0.9, 0]) {
    let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float,
        staticMeshes: scenery, skinIdentifier: characterID, skin: binding,
        skinShadow: window, budget: budget, sharedBudget: ledger)
    // Use the pose-bearing encode or encodeTemporal overload on this renderer.
}
```

After deformation, draw the current indexed mesh into one private 512 × 512
depth32Float texture on the frame's command buffer. Reuse the ordinary
snapshot vertex shader, instance record and vertex stream. The skin
admission rule allows only one pose submission until completion or
abandonment. No previous pose or CPU readback is needed for the shadow.

The light-space window follows the actual view sun. Snap its horizontal
and vertical coordinates to texels. The depth interval spans ±2 radii.
Samples outside the volume receive no additional occlusion. A 2 mm
receiver bias and four bilinear depth comparisons keep the edge narrow
near contact. Offset the taps by at most 1.5 texels per axis using a
single blocker depth estimate. This approximation can miss thin blockers
and truncate shadows at the edges. It requires a nearby view origin for
sub-texel precision.

Only other standard metallic-roughness surfaces receive the new shadow.
It reduces the direct sun term alongside existing box coverage. The same
receiver retains its indirect light, local lighting and emission. This
path excludes self-shadowing, legacy materials, skin profiles, glazing,
local-light shadows and changes to motion vectors. An absent actor,
missing view sun or zero sun intensity uses the original color pipelines
without reading the last map.

## Resource limits and recovery

Charge one texture, 1,048,576 logical resident bytes and one extra draw
when casting. The existing shared renderer lease owns the texture charge.
The mesh limit bounds the extra draw to 12,288 indices. Allocation and
pipeline setup can fail. A consumer can omit the option at setup.
Abandon an unsuccessful encode, discard affected temporal history and
retry with a fresh frame. Driver and pipeline bytes remain outside the
logical count. Rebuild the [optional shader artifact](0132-snapshot-metal-library-artifact.md#abi-21-posed-shadow-receivers)
and its manifest together.

## Evidence and limits

`testSnapshotSkinShadowFollowsThePosedSilhouette` checks a wall one metre
behind an animated quad. A diagonal sun shifts the shadow by one metre.
Stretching the quad must darken the newly covered receiver by more than
0.02 linear red while an unrelated sample stays unchanged. The test covers
three material variants, repeated poses, removal, an overhead light and
recovery. `testSnapshotSkinShadowAdmissionAndRelease` covers byte, texture
and draw refusal, retry and lease release.

Run the [matched walk](../development/skinned-mesh.md#posed-shadow-comparison)
for the independent flat-ground projection. A shadow moving across a
stationary receiver leaves the receiver's own motion vectors in place.
Temporal trails, other lights, multiple actors, standing and moving
self-shadows, independent content and physical performance remain open
under [#74](https://github.com/mehul0810/aegis-engine/issues/74) and
[#10](https://github.com/mehul0810/aegis-engine/issues/10).
