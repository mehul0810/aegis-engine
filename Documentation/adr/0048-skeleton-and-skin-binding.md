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
