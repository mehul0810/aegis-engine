# Bounded independent character playback and deformation (#14)

The existing SkeletalClipPlayer operates on one rig's ordered clip
set. The generic SceneTraceRenderer's CPU skin path deforms one
SkinBinding to a SceneRenderMesh; placements of that mesh identifier
share the same deformation. CharacterAnimationRoster composes those
public primitives for a finite active set and separates immutable rig
assets, actor lifetime and per-actor rendered geometry identity.

Construct the roster with up to 16 immutable rig/skin/clip definitions,
up to 32 clips per rig and a caller ceiling of at most 65,536 source
keys. Each rig holds at most 256 joints. Spawn a consumer-owned actor
ID and nonzero generation, select a rig/initial clip and assign a
distinct mesh ID. Bound the active set to at most 64 actors and 16,384
aggregate joints. Different actors on the same rig reuse its source
arrays but own independent clip phase and transition state. The
consumer must issue a new generation on lifetime reuse, maintain
globally valid IDs, and own external mesh registration and retirement.

For an active actor replacement, use `replace(_:with:rigID:meshIdentifier:initialClip:wrap:)`
instead of separate removal and spawn. The expected actor must match the
current lifetime and the replacement uses the same ID with a strictly
greater generation. The complete roster remains unchanged if the rig,
mesh identity, clip, generation or budget is refused; a full-capacity
roster can reuse its retiring actor's resources in this transaction.
A successful replacement starts a new clip and previous=current without
advancing the tick. The consumer must retire old GPU/deformation history
using the generation change, even when the numeric mesh ID is reused.
The API does not retain tombstones for actors removed separately.

Advance with one update for every active actor, a fixed step interval
and the expected completed tick. Choose elapsed clip time or accepted
travel distance with the existing player, and optionally request a
same-rig transition/cut. Updates process in stable actor-ID order.
Invalid/missing/duplicate/stale updates, incompatible clip selections
and failed palettes refuse the complete batch. No actor can commit a
new phase or previous pose on a failed batch. The accepted snapshot
contains each actor's previous/current pose, clip phase, stable
identities and immutable skin; new actors initialize previous=current.
An explicit zero-duration clip cut resets previous pose to the new
clip start rather than preserving the stale pre-cut pose.

CharacterMeshBatch.bake, in AegisMetal, preflights aggregate vertices
(up to 262,144) and logical source/deformation mesh payload (up to
64 MiB), then uses the established CPU linear skinning initializer for
each actor's distinct mesh ID. The returned meshes can feed the
existing SceneTraceRenderer deformedMeshes path; its additional
registry/triangle budget remains authoritative. Failed skinning refuses
the entire result. It is a serial CPU reference, not a new GPU skin
pipeline or a guarantee of 64 active native actors at display rate.
No asset upload or renderer lifetime changes are performed by the
bake API. Vertex-history compatibility still depends on actual actor
lifetime, mesh/bind correspondence, visibility, camera and frame gates;
previous poses alone do not establish temporal history.

Keep authoritative gameplay, clip event cursors and contacts in the
consumer. Integrate optional sampling/LOD using the existing relevance
grant and only where mandatory effects are unaffected. No global world
or population cap follows from this active-set contract.

Regression sources cover two independent actors with a shared rig,
different travel/elapsed phases, explicit cut, input reordering,
atomic failure and retry, stale tick/generation, mesh alias refusal,
and aggregate-budgeted distinct positioned CPU meshes. No tests/builds
have been executed for this draft. Actual independently pinned
multi-character rendered animation, native GPU skin resource sharing,
motion vectors, near/far LOD, feet/contact quality, physical pose
uploads and CPU/GPU/presentation/memory budgets remain open under #14.
No maturity promotion follows.
