# Bounded analytic visual particles

Issue #98 opt-in Metal pass for stationary-source ballistic visual cues
(e.g. light rain streaks and short-lived luminous dust). A game supplies an
immutable frame with session generation, exact simulation tick (60 Hz),
frame ID and at most 32 uniquely identified emitters. Seed and ordinal
determine variation; age is reconstructed from exact integer birth/death
bounds and a small relative age, not a large floating-point clock.
A finite burst retires completely; continuous emitters have at most 1,024
live particles each. Pause by holding the tick, reset by advancing generation,
and unload/remove by omitting the emitter from the new caller-owned frame.
A stale generation or frame ID is refused before any encoding.

After ordinary scene rendering, before tone mapping, call the frame-owned
overload on the same retained SceneSnapshotFrame and existing color/depth
targets (or use a caller-owned retaining command). Do not insert this custom
pass into a scheduled graph's unresolved intermediate targets. Visibility
mask and a guard-band frustum around the conservative motion sphere reject
whole emitters. A deterministic stable-ID round-robin quota admits at most
8,192 billboard instances, keeping newest particles and preserving one cue
per visible emitter when the caller budget permits. Zero disables the pass.
The GPU computes trajectories analytically; no persistent simulation buffers,
sort list or extra attachment is allocated. A maximum 24×24 pixel billboard
bounds the nominal covered area per particle before clipping; actual overdraw
and fragment time must be measured. Draws read depth without writing it, and
add emissive RGB to existing HDR/sRGB color without changing target alpha.

Scope is additive emissive cues only; no general alpha transparency,
collision, moving emitters, precipitation shelter, shared simulation state,
or volumetric effects. Caller is responsible for the foreground placement
relative to transparent layers and authoritative frame/generation identity.
Previously submitted commands are not cancelled; existing completion
ownership applies. GPU shader compiles on construction and failure leaves
the previous scene path usable. The existing rain pipeline remains default.
Tests are source only; physical tier replay, camera cuts, sample visual
comparison, GPU/CPU cost and independent game qualification remain open.
