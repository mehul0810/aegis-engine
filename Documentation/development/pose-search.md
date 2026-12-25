# Contact-constrained clip search

`PoseSearch` adds a small motion set to the existing `SkeletalClipPlayer`
for [#14](https://github.com/mehul0810/aegis-engine/issues/14) and
[#80](https://github.com/mehul0810/aegis-engine/issues/80). Build it outside
the frame loop from one rig with a single root at joint zero, 2–256 joints,
up to 32 clips with 65,536 total keys, 1–512 unique clip/time samples and
1–16 distinct non-root feature joints. The player checks the full ordered
rig and bind space. Each sample must leave room for the positive prediction
horizon within its own take.

At a transition, supply the desired XZ displacement over that horizon in
the same axes and metres as the authored root track. Use the authored
support label at the destination instant. Only exact contact matches are
eligible. Position features are joint origins in skeleton space relative to
the root. The search removes root translation before composition so small
offsets survive large root coordinates. Playback validates the original and
centered hierarchies before publication. A failed advance preserves the
previous pose and time. For each candidate the search combines mean squared joint
position distance from the currently blended pose and squared horizontal
root displacement error. Trajectory weight ranges from zero to one.
Equal costs prefer the lower clip index, then earlier time.

Call `select` only when requesting a transition. It plays the selected offset
with a caller-chosen fade, clamping at the clip end. Call `advance(seconds:)`
between decisions. The game retains controller ownership, world movement,
contact detection and any foot correction. In-place takes have zero root
displacement and cannot distinguish travel by trajectory alone. The label
does not enforce physical foot locking.

The experimental `checkpoint` and `restoreCheckpoint` methods persist the
owned clip player at a completed tick and bind it to the search horizon,
ordered feature joints, contact-labelled samples and computed candidate data.
They use `PoseSearchCheckpointBudget` to limit total record bytes, candidate
count, feature vectors and the nested player work. Restore validates the
published and frozen fade poses in the root-relative search frame before
changing the player. Call these bounded operations outside the frame loop.
The checksum detects accidental corruption, not malicious alteration.

`PoseSearch` does not retain the last returned selection or contact: a game
that needs those values must save them with controller, world, IK and event
state at the same tick. Renderer history is separate. This checkpoint does
not promise cross-platform bitwise replay or general motion-matching state.

Run `swift test --filter PoseSearchTests`. Two synthetic opposing takes must
select exact offsets under pose, trajectory and contact constraints, keep
the previous pose unchanged at an interrupted fade, and reject a mismatched
rig, invalid offsets and missing support. The index groups by exact
contact and partitions at medians, with up to six splits per path. Pure
pose and pure trajectory queries use their corresponding axes. Mixed
queries use a combined tree. Each references the same ordered candidates.
Traversal includes tied bounds to preserve the earliest matching sample.
A constant feature set falls back to a full bucket scan. The 512-sample
admission limit remains in force. `selectMeasured` reports examined and
pruned exact-contact candidates. These counters measure work, not latency.
The `IndexedPoseSearchTests` compare against an exhaustive oracle.
Whole-body animation quality, ragdoll recovery, physical drift and crowd
cost remain separate gates.

The release demo's `--rig-clip-check` also exercises this API with the
original diagnostic humanoid and the retargeted longer-legged rig. It checks
four interrupted selections, valid skinning matrices during playback and
recovery after an unavailable contact. These in-place clips use pose-only
scoring with authored support labels. This checks the playback contract.
It does not verify ground contact visually or qualify a production actor.

Use `advance(seconds:distanceMetres:metresPerCycle:)` for travel-driven
playback. Pass accepted distance after collision resolution and the stride
length of the full authored take. Zero distance allows the fade to finish
while holding phase. A selected offset still clamps at the end. The rig
check uses one synthetic metre per take to exercise blocked and moving
steps on both skeletons. This distance is not a calibrated human stride.
