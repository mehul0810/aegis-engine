# Silent conversation attention

[Issue #198](https://github.com/mehul0810/aegis-engine/issues/198) owns the
listener side of a game-authored exchange. `ConversationAttention` in
`AegisCore` is an opt-in animation control primitive, not a dialogue manager,
speech generator, physical gaze solver, or social policy. This is an
implementation slice; it does not change the capability qualification registry.

## Consumer contract

- Allocate one controller per active silent listener using a nonzero stable
  lifetime ID and a game-authored `Profile`. Retain it across near/far view
  changes; do not share its state between listeners.
- Build at most `maximumCandidates` (1–64) candidates with unique increasing
  lifetime IDs. Resolve live participants and their signed yaw/pitch angles
  relative to the listener's neutral anatomical frame. The controller does not
  turn vision, heard memories, or a participant ID into automatic knowledge of
  a live character. Supply only game-resolved live targets.
- A `Candidate.speaker` consumes the existing `DialoguePlayback` cursor,
  rejecting interrupted and completed lines. The game selects actual speaker
  participants from its turn events. Overlapping lines may both be supplied.
  `Candidate.interruption` uses an original `NPCDecision.Memory` observation
  timestamp for a momentary nearby stimulus. Keep this timestamp stable for
  one glance; a new event is a new observation. Priorities are game-owned.
- Call `advance` once per consecutive simulation tick at the configured rate.
  A non-listening update releases all target IDs and eases the pose to neutral.
  Omit targets when their lifetime or eligibility ends. A removed or expired
  target is released on the next tick, including at reduced cadence.
- The returned eye, head and torso values are **additive joint-local** yaw/pitch
  offsets in radians. The consumer maps these to its own validated anatomical
  joint axes and composes them with base motion; the values are not world-space
  quaternions or a rig retargeter. The eye residual leads the slower head and
  torso. The rig may choose tighter limits than this profile. Feed the
  normalized eye residual into `sample.silentFace(over: authoredSample)` to
  retain the existing blink, smile and brow while suppressing jaw/round speech
  values for listeners. Do not use this overlay on a speaking character.

The first valid candidate is selected immediately (largest priority, smallest
ID for ties). A competing candidate must exceed the held score by at least the
configured positive margin for the configured dwell. Expired/higher-priority
distractions use the same rule; expiry or disappearance of the held target
forces immediate reselection without retaining stale references. The
interruption lifetime is measured from the observed tick, not from when the
listener finally turns. Persistent stimuli should not be resubmitted as new
observations solely to prolong a glance.

At distance, candidate priority rescoring is staggered by stable listener ID
and the configured stride. The near/far distance thresholds provide hysteresis,
and cuts refresh priority without snapping the existing pose. A candidate's
lifetime and pending competitor's eligibility are checked every tick, even at
reduced cadence. Eye/head/torso smoothing always runs at the fixed tick rate.
As a result this is bounded **priority-selection** reduction, not a claim that
all sensing or animation work is skipped. The supplied input list and its
lifetimes remain the game's responsibility.

## Acceptance still required

The added XCTest source describes a fictional overlapping exchange, short
competition, sustained speaker change, distraction and expiry, reduced
selection and lifetime removal, invalid admission, silent expression and
bounded pose changes. These are deterministic numeric controls, not physical
motion or audible-sync evidence. No tests/builds were executed for this draft
under the owner's requested workflow.

Before qualification, pin an independent three-character consumer; author
per-rig local axes and pose targets; freeze expected selection/turn delays,
angular error, neutral recovery, memory, tick workload and p95 timing budgets;
inspect matched close/distant views through interruption, walking and LOD
transitions; measure CPU cost and resident state with many listeners and
verified input cadence; compare authored target and visible joint traces, and
record engine and consumer revisions, hardware, fixture, steps and results.
A physical capture and independently reviewed visual reference remain open
under #5 and #198. This implementation changes neither default game behavior
nor the maturity of any existing capability.
