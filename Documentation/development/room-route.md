# Native room route

This opt-in sample owns a six-metre room, adjoining slab and deterministic camera path.
Run from the repository root on a Metal Mac with Blender installed.

```sh
swift build -c release --force-resolved-versions -j 2
python3 Scripts/test-room-route.py /Applications/Blender.app/Contents/MacOS/Blender .build/release
```

The script starts two factory-clean Blender processes, compares SHA-256 for GLB,
embedded glTF and cooked output, then runs the native demo offscreen. To check
presentation separately, keep a disposable export and run without the offscreen flag.

```sh
work=$(mktemp -d)
/Applications/Blender.app/Contents/MacOS/Blender --background --factory-startup --disable-autoexec --python-exit-code 1 --python Scripts/export-route-room.py -- "$work/room"
.build/release/aegis-benchmark --compile-static-gltf "$work/room/room.gltf" "$work/room/room.mesh.json"
.build/release/aegis-demo --room-route-check "$work/room/room.mesh.json"
```

## Acceptance and limits

These observations apply to the engine sample on an M1 Max, macOS 27.0.1,
640 by 360 SDR Metal readback. Frame equality is within a run. Machine-dependent
timings and hashes are diagnostics. No independent consumer qualification,
display quality, throughput or default renderer change follows from this check.

1. **Static assets (#6).** Blender 5.3 generated the original geometry. The
   existing storefront conversion removes unsupported exporter metadata before
   compilation. The pack has 192 vertices and three ranges of 180, 72 and 36
   indices. A malformed pack leaves the same renderer and identical frame.
   Only the supported static subset is exercised.
2. **Platform (#158).** Report Metal 4 OS availability and device support
   separately. An ordinary Metal event gates the scheduled draw. Injecting its
   absence selects the direct draw with identical pixels. This does not run Metal 4.
3. **Selection (#132).** A temporary registry selects a real draw using the
   executable digest, reference frame, OS and device identity. Missing, stale,
   hardware-mismatched and unavailable-resource cases require explicit rejection
   reasons and identical fallback output. One trial per path exercises the
   selection contract only. It cannot establish a speedup or qualify a rollout.
4. **Interior (#145).** Two orientations and two origins exercise the centre
   and both sides of the doorway at camera height. Check mesh triangles,
   rigid-body rays, navigation and rendered views through the opening.
   The ground-plane model excludes overhead clearance.
5. **Coordinates (#71, #88).** Destroy the runtime entity, reload sector 901
   under a shifted origin, preserve ID 700, tick and exact absolute position,
   and reject a duplicate. Mesh resources remain loaded in this process.
6. **Physics (#13).** Match the full public capsule state for all 120 ticks on
   the cooked floor against an uninterrupted run. Reject body eight at the
   seven-body Swift limit and reuse the released slot. Refuse a [short scratch
   grant](../adr/0234-character-move-scratch.md) before the first tick and the
   direction change, then retry each with the exact bound. At tick 24, add a
   288-triangle floor patch in the spare slot. With the full grant, require
   [contact refusal](../adr/0235-capsule-contact-admission.md) without a state
   change, remove the patch and resume on the original floor. Compare
   separate movement and rigid calls with [one combined tick](../adr/0236-character-physics-tick.md).
   Use two 1/120 s clock advances per tick. Match all three retry runs against the
   uninterrupted baseline. In each, refuse a grant short by one byte at
   ticks 0 and 60 and retry the second half with that API's exact grant.
   Both contact and grant refusal must preserve the pending half tick.
   The [pair run](../adr/0237-shared-character-tick.md) submits the follower
   first and puts the dense patch under it. Preserve both states on refusal,
   then check matching ground state and one metre of separation along +Z
   within 1 mm throughout. Keep the floor's shared triangle indices so its
   internal diagonal does not create a false ridge.
   Native exhaustion and fatal paths remain untested.

   **NPC movement (#82).** On the same floor, feed [staged decisions](living-world.md#sharing-navigation-work)
   to the two controllers at 60 Hz. Cook the [indexed floor](sector-planning.md#indexed-level-floors)
   from the same triangles as Jolt. Removing one triangle must leave at
   least one grid corner unsupported. Restore both faces and reuse the
   cooked support for both reservation states. Build the [navigation grid](sector-planning.md#building-local-connectivity-from-walls)
   from the same five wall bounds as Jolt, with 0.3 m clearance at each
   centre and throughout each one-metre step. Use at most two searches and 30 cell
   expansions per tick. Require a heard target and a route through the
   crossing. The peer hears a separate cue for an unreachable cell and
   acts on memory when that cell is reserved for it. Require a new route
   around the reservation, loss of sight behind the peer and loss of
   sight of a lower-priority exterior stimulus behind the actual wall,
   a detour while the peer occupies the cell and a stationary tick with the
   navigation grid unloaded. Require both goals within 240 ticks,
   at least 0.6 m between centres and arrival within 1 mm of cell centres.
   Replay with a one-byte grant deficit at the initial sound and the
   reservation change. Compare every accepted decision report and both capsule
   states to uninterrupted playback. The sample owns cell scale, routing
   policy and stimuli. This check has no NPC rendering or crowd-scale claim.

   **Stair flight (#82).** Add four one-metre collision treads with
   0.1875 m rises to the cooked floor in a separate physics world. An NPC
   must hear the goal but find no route with a 0.125 m step allowance.
   On a new grid with a 0.25 m allowance, reuse the remembered goal and
   follow the [tread targets](sector-planning.md#stairs-and-raised-landings)
   up and back at 60 Hz. Each of eight arrivals must be grounded within
   1 cm horizontally and 3.5 cm vertically within 90 ticks. Compare every
   capsule state across two fresh worlds. The treads are collision fixtures
   only. This checks controller movement without animation or visual proof.

   **Ramp (#82).** Repeat the same eight-arrival check with stair climbing
   disabled. Use the [heightfield grid](sector-planning.md#ramps-from-indexed-heightfields)
   and the indexed Jolt mesh from one five-cell tile. Between two flat
   landings the surface rises 0.75 m over 3 m. Reject the 12.5% grade
   allowance, then reach the remembered goal with a 25% allowance. Use
   the same per-arrival limits and compare both simulation traces. This
   geometry is also a collision fixture.
7. **Opening (#74).** Match open, disabled and grazing diffuse fractions to a
   128 by 128 midpoint integral within 0.002. The directional light changes the
   interior readback. Disabled means zero contribution. GI is outside scope.
8. **Probes (#7).** Check 36 linear RGB samples across two authored slots, six
   faces and three mip levels within 0.01. A short replacement must leave the
   probe samples and rendered room unchanged.
9. **Lookup (#7).** A compute pass supplies a 2 by 2 RGBA16Float table to a
   fragment pass in the same command buffer. Compare all 1,024 pixels of a
   linearized 8-bit SDR room crop against linear-light multiplication within 0.01 per RGB channel.
   A nonfinite update retains the exact image and a valid update changes it.
10. **Atmosphere (#84).** Reuse the route's storm at tick 32. Enclosure stops
    rain immediately. Haze and wetness fall indoors and rise outside. Cuts
    reset both. Replay six readbacks exactly and isolate haze and wetness with
    separate controls. The earlier environment presentation gate remains open.

The December 14 local release run used Blender 5.3.0. Both clean builds yielded
pack SHA-256 `b7c0d530faeaadcc432bbb5fb42d03747f0fdce4b53daf4614325ac4b8bbdf40`.
The visible launch timed out waiting for a positive drawable presentation time.
The window reported visible. Only the offscreen Metal checks passed.

## Visibility and planar reflection

The room route also checks a two-instance camera query. A Metal kernel tests
bounding spheres against an axis-aligned symmetric frustum. The sample reads
the two flags synchronously and submits the survivor. Compare the result to
an unculled draw and the renderer's CPU camera index. Reusing a mismatched
index must fall back to scanning, then a matching index must work again.
At 7 m the full mesh carries a 2 cm facet (98 triangles). At 24 m the
two-pixel projected error budget selects the original 96 triangles and the
frame must match a direct draw of that level. The GPU test covers visibility
only. LOD selection stays on the CPU. No indirect drawing or occlusion claim.

For a full-view planar mirror, all room vertices must lie on the retained
side of the plane at z = −9 m. Render from the reflected eye and reverse
columns on the CPU. At two lateral positions, project the back-wall edges,
compare to a pinhole reference within 0.001 pixel and the rendered silhouette
within one pixel. Reject an eye behind the mirror and reproduce the first
image exactly. This excludes intersecting geometry and material compositing.
See the [planar view contract](../adr/0078-planar-reflection-view.md).

## Current device compatibility matrix

The sample owns its report, command queue and room resources until drain.
Treat an absent device or display as unknown. Never infer availability from
the model string. If the optional event is unavailable, use the ordinary
direct path. Recheck after device, OS, executable or workload changes.

| Layer | Observed for engine e2dbcd913ba075c0c8ab23912b9f2829d099adb4 | Boundary |
| --- | --- | --- |
| Build | arm64 Swift 6.4 release, Mach-O minimum macOS 14.0 | Deployment floor only |
| Runtime | Apple M1 Max, 32 GiB, macOS 27.0.1 (26A434) | One physical host |
| Display | ID 1, 3456 × 2234 mode, reported 120 Hz, advertised maximum 120 FPS | No measured presentation |
| Feature discovery | Metal 4 OS available and device family reported, ordinary Metal event available | No Metal 4 execution or selection claim |
| Fallback | Scheduled draw with event, direct draw with injected absence, identical offscreen result | 640 × 360 only |
| Selection | Missing, stale, hardware mismatch and resource denial selected direct. Matching trial selected scheduled | Temporary fixture evidence only |

Use the release build and Blender 5.3.0 command at the top of this document,
prefixing the Python invocation with `/usr/bin/time -l`. Also run
`xcrun vtool -show-build .build/release/aegis-demo`,
`/usr/bin/time -l .build/release/aegis-demo --hardware-report` and
`swift test --filter NativeHardwareReportTests`.
The release demo SHA-256 was
`9e22c186a06b3c10bab65ac85524a7d8249eeb655140e3c10f0e70e2ac63e86e`.

The report measured 605 bytes, 0.48 s and 19,447,808 peak resident bytes
against limits of 1 MiB, 2 s and 128 MiB. The two-export room command
measured 2.73 s and 263,487,488 peak resident bytes against limits of 90 s
and 512 MiB. The process measurement is distinct from the room's 31,317,776
estimated peak bytes and zero outstanding at teardown. Four hardware
tests passed including missing-device and missing-display inputs.
These checks cover engine discovery and fallback. A separately pinned
game needs its own measurements for any technique qualification.

## Compute admission and retirement

[SerialComputeGrid](serial-compute-bindings.md) is shared by the HDR lookup and deformation
passes. Both keep their existing tighter resource limits and require a
retaining, unsubmitted command on the original queue. Width is 1–4,096,
height 1–2,048, depth one and total threads at most 1,048,576. The lookup
binds its tracked private RGBA16Float texture for writing. Encode consumers
before the next update. Deformation reads immutable geometry and influences
and writes slot-owned vertices and tangents from the slot palette. Keep
each slot until its command completes or fails. To cancel, abandon an
unsubmitted skin command and never commit it. Submitted work must drain.
An invalid request does not authorize reuse of an in-flight slot.

```sh
AEGIS_MEASURE_COMPUTE=1 swift test -j 2 --filter 'HDRLightingLookupPassTests|SkinDeformationPassTests'
```

The combined test compares 24 one-at-a-time submissions with 24 at depth
two on one queue. Each command skins three vertices and writes a 13 × 7
lookup, then copies the first texel for a changing input. Require identical
vertex bytes and texel values and GPU p95 below 33.34 ms on the reference
Mac. CPU times cover encoding and submission. No concurrent execution on
separate GPU queues or independent consumer qualification is inferred.

On Apple M1 Max with macOS 27.0.1 and Swift 6.4 at
`e40c58451f49118cf565f7bfeae446de55670a3d`,
`AEGIS_MEASURE_COMPUTE=1 swift test -j 2` produced matching output for
24 commands at each depth. CPU submission and GPU p95 were 0.0494 and
0.1906 ms at depth one, 0.0395 and 0.0620 ms at depth two. Both GPU
tails were within 33.34 ms. The small paired fixture does not establish
an advantage for concurrent execution in a game.

## Shared weather clock (#17)

    AEGIS_ROOM_WEATHER=1 AEGIS_CAPTURE_WEATHER=1 python3 Scripts/test-room-route.py /Applications/Blender.app/Contents/MacOS/Blender .build/release > room-weather.log

Use a new disposable log. The capture option adds three base64 lines
prefixed with `roomBGRA=`. Each is a tightly packed 640 × 360 BGRA8
sRGB image. The preceding SHA-256 covers its decoded bytes. Omit the
capture variable for timings and hashes only. No display or audio device
is needed for the weather extension.

The lab samples an accelerated morning at 09:00, 10:30 and noon. One
EnvironmentState determines daylight, atmospheric extinction, wetness,
a horizontal water plane above the slab, reed angle, vehicle drag and the
gain of a seeded, filtered noise excerpt. A new offline AVAudioEngine
renders each 4,800-frame mono excerpt at 48 kHz. These are independent
checkpoints, not a continuously playing mix. The fixture owns all bindings.
Wind in cm/s converts to m/s before evaluating drag on a body travelling
at 10 m/s. The gameplay query runs without the renderer. See also
[the presentation-disabled comparison](playback-and-weather.md).

Require silent dry audio followed by increasing RMS below 0.13, repeat
error under 0.000001, drag within 0.00001 N·s and heights 0.32, 0.17
and 0.02 m within 0.00000001 m. Reject invalid tide amplitudes. All
three images must be distinct and each repeat identical. Resetting only
light intensity, water height or wind must change the final image.
The renderer is limited to three meshes, three instances and 16 MiB
of logical resources. Require p95 below 33.34 ms for serial offscreen
readback over 30 frames after five warmups per checkpoint. Audio setup
and offline mixing are excluded from that interval. The host restores
the previous renderer on exit, including failure.

This exercise covers a planar height proxy and a single reed. It leaves
fluid dynamics, continuous spatial audio, visible presentation and
cross-device measurements unverified.
