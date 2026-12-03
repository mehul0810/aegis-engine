# ADR 0048 — Validate skeletons and skin bindings in Core

An original game-supplied rig needs a checked hierarchy and a pose reference
before it can use GPU skinning. Core owns this validation and evaluation. Asset
parsing, playback and GPU allocation remain separate consumers.

A game assigns a unique skeleton ID to each ordered rig layout. Reuse an ID
only for the exact same layout and bind pose. Stable joint IDs are unique
within a skeleton. Parent indices precede children, which makes the
hierarchy acyclic and permits one forward pass. The consumer chooses a joint
budget. Poses carry the skeleton ID and one local transform per joint.

Transforms use right-handed column vectors, metre translations and unit
XYZW quaternions. Compose local matrices as T × R × S and compose child
globals by multiplying the parent global on the left. This follows the
[Khronos transform convention](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html#transformations).
The current binding derives inverse bind matrices from the global rest pose.
Palette entries are the current global multiplied by that inverse bind.
Reject nonfinite transforms, unusable binds, and overflow during evaluation.
Positive scales are supported. Mirroring is outside this contract.

A skin binding owns a validated mesh, a skeleton and four lanes per vertex.
Validate every index, including zero-weight lanes, before any consumer can
use them. Require finite nonnegative weights with a sum near one and
normalize accepted rows. The 16-bit index representation and current
mesh vertex limit bound this binding. It carries no file parser or GPU buffers.

Unit tests verify a numeric parent rotation and child translation,
rest-pose identity skinning, wrong-skeleton poses, hierarchy and budget
failures, nonfinite transforms and malformed influences. The next gate
is a synthetic deformed mesh rendered through the actual Metal path, with
an independent position oracle and an unchanged static-render control.

## Offscreen Metal oracle

`aegis-benchmark --skinning-reference` runs one bounded eight-vertex,
two-joint fixture. A Metal compute pass applies all four validated influence
lanes. The render pass reads the deformed positions directly on GPU.
An independent CPU oracle blends the input position with an explicit
quarter-turn about the child pivot and supplies a matched render control.

On the M1 Max, maximum position error was 7.45 × 10⁻⁸. Both the bind-pose
and posed silhouettes matched their controls byte for byte at 256 × 256.
The pose changed 5,036 pixels. The working buffers charge 576 logical
bytes excluding oracle and bind controls, the index buffer, frame targets
and allocation overhead. In 24 compute-only command buffers after four
warmups, GPU median and p95 were approximately 0.012 ms and 0.013 ms.
These timings include GPU command overhead for a tiny fixture.

The benchmark shades a flat silhouette. Normal and tangent deformation,
clip playback, queue-safe palette ownership, production rendering, imported
rigs, and a native rigged-player hook remain open.

## Frame-owned deformation pass

The package-level `SkinDeformationPass` adds positions, normals and tangents
in the renderer's existing vertex and tangent layouts. It shares immutable
rest data across up to three slots. Each slot has its own palette and output
buffers. Budget all buffers before allocating them, and accept only fresh
commands from the selected queue. A busy slot stays reserved through
completion or failure. A caller that encodes successfully must submit the
command and may consume the results later in that command. The API assumes
serial CPU access.

Apply the blended matrix to positions and its inverse transpose to normals.
Transform and orthogonalize tangents and account for an orientation flip.
A degenerate blend retains the rest basis, and a nonfinite transformed
position retains the rest vertex. The shader uses a floating-point mode that
preserves these checks. The physical Metal tests cover nonuniform scale
against an analytic oracle, independent queued slots, reuse after completion,
budget and queue rejection, singular blending, and position overflow.

The pass is available to engine targets. The default street and native
renderer do not yet consume it, and position-only benchmark timings do
not measure this pass or a representative rig.

## Lit renderer integration

A consumer can configure `StreetRenderer` with one `StreetMeshSkin` whose
binding exactly matches the registered handle and mesh. The opt-in
`encodeSkinned` takes an explicit scene, pose, and frame slot. All placements
of the handle use that pose. It encodes deformation in the same Metal command
as the scene and binds its vertex and tangent buffers. The ordinary
`encode(snapshot:...)` still draws the static mesh.

Use a fresh command from the renderer's queue. Submit it after either
`.sceneEncoded` or `.deformationOnly` so the acquired slot can retire.
Present only when the scene was encoded. A rejected pose or submission
that throws before deformation acquires no slot.

In the physical Metal test, a lit normal-mapped mesh matched a separately
authored quarter-turn control byte for byte. The bind-pose and unskinned
submissions matched the original output while two frame slots were
encoded before either command was submitted. Wrong mesh registration and
missing placement were rejected. The native game host, independent poses
for different placements of one handle, rig import, and representative
animation timing remain open.

## Native game-owned poses

A consumer creates a `NativeStreetScene.SkinnedFrame` and uses the skinned
scene initializer with `StreetMeshSkin`. The native host uses three in-flight
slots. An optional `SkinnedUpdate` receives the previous snapshot and pose
together and returns their replacement. An invalid handle, a foreign
skeleton, or a nonfinite evaluated palette leaves the last accepted frame
intact. At present the native session validates the changed pose and the
renderer evaluates the palette again while encoding. This should be measured
before integrating a large rig.

The native driver commits any acquired deformation work even if it cannot
present a frame. Work-only commands retire their slots and are counted
separately from requests that expect presentation callbacks. Tests verify
movement and byte-identical reset in both SDR and HDR-resolved native pass
readbacks. The tests exercise the error accounting separately.

Run `aegis-demo --rig-lab` for an original synthetic arm. Move with A/D
or the left and right arrows, switch pose with E, or restore bind pose with R.
The importer, animation clips, multiple separately posed characters,
interactive performance and representative rig validation remain open.

The M1 Max rig background probe completed all 138 submitted commands and
received 138 callbacks with zero presentation timestamps. The window was
occluded. Visible keyboard play remains unverified.

## Local transform clips

`SkeletalClip` samples immutable, sparse local transform tracks for a specific
skeleton. A caller supplies the clip duration and the maximum number of
keyframes before validation. Each track owns one joint, uses finite strictly
increasing times, and holds its endpoints outside its authored interval.
Untracked joints use their rest transforms. The caller owns the clock and
chooses clamping or looping, including whether a loop's first and last poses
match.

The sampler searches each track by time, blends translation and scale
linearly, and uses shortest-arc quaternion interpolation. The native rig lab
scrubs a three-key clip. `aegis-demo --rig-clip-check` drives the same reducer
without a GPU or window and verifies the scrub, pose switch and reset.
The native SDR and HDR-resolved tests drive an interpolated pose through Metal.
For a crossfade, sample each clip at its own time and pass the two poses and a
weight in 0...1 to `Skeleton.blendedPose(from:to:weight:)`. Both endpoints
must match the rig identity and joint count. The blend uses the same local
TRS interpolation as clip sampling before hierarchy or inverse-bind evaluation.
The caller owns transition timing. The [transition fixture](../../Tests/Unit/SkeletalTransitionTests.swift)
checks the hierarchy and skinning palette against a hand-calculated midpoint.
Foot contacts, event tracks and representative playback cost remain open.

## Data-driven rig fixture

AegisAssets now loads a self-contained [rig and clip pack](../development/skinned-mesh.md).
The lab consumes the bundled file instead of constructing its mesh, weights
and tracks in Swift. It reuses static mesh decoding, Core rig validation and
the native pose reducer. Apply the shared JSON shape scan to both pack
layers before decoding. Keep direct glTF rig import as a separate gate
because hierarchy conversion and explicit inverse binds need their own
validated source contract.
