# Optional routed mix policy (issue #196)

`AudioCueMixer` keeps its existing admission, resident-clip, fixed-rate
48 kHz and block-size contracts. A game opts in with
`configureMix(profile:levels:)` and selects one of four fixed bus roles at
admission (dialogue, effects, ambience, music). Existing callers without a
mix profile keep the existing render path. A cue's importance is independent
of voice-admission priority; a consumer must still admit critical voices.

The game owns normal/reduced-range presets. Supply normalized background
gains for active dialogue and important cues, attack and release time
constants in seconds, and a sample-domain output ceiling. The smaller
background target wins during overlap. Important and dialogue voices
retain their bus gains; all other voices receive the common duck envelope.
The controller follows admitted usable voices for their entire clip
lifetime (including silent samples), rather than tracking instantaneous
loudness. User-muted or zero-spatial-gain drivers do not duck other buses.
Mute is immediate, and playback cursors keep advancing even when muted.

Change the profile without changing user levels by omitting the optional
levels argument. `mixLevels` exposes the effective user controls so a
consumer can carry them into another output instance. A pause is absence
of a render pull; it holds both cursor and envelope. `stopAll` removes
voices and resets transient attenuation, while retaining profile and levels.

Before summation, the optional path derives independent conservative peak
bounds for dialogue/important and background voices from their left/right
positive gains. Reserve headroom for the first group; allocate only the
remaining headroom to the second. When a group's demand exceeds the
available budget, apply a common scalar across both channels, preserving
its stereo balance. The proof relies on normalized source samples and
convex linear interpolation, not on observed cancellation. The output
clamp is a numerical safety guard. Conservative bounds may suppress
background unnecessarily, and abrupt voice admission or explicit mutes
can change headroom allocation immediately. This is not an artistic
loudness solver, a true-peak limiter, or a compression mastering preset.

The alternate path uses the same voice cursors, sample buffers and spatial
admission controls. Work is at most two voice scans per sample (16 voices,
1024 samples). Only the existing output block is allocated, with fixed
scalar/vector control storage and no bus routing graph. The profile computes
exponential coefficients once; callback timing and allocation behavior
have not been qualified. Retain this as a synchronous reference outside
the real-time callback.

Regression sources compare exact bounded sample outputs, disjoint channel
bounds, cue overlap/recovery, block subdivision, user mutes, and malformed
configuration. They were not executed for this draft. The independent
consumer and native backend still need bounded real-time routing, measured
loudness and intersample peaks, output-change and pause/resume evidence,
listen checks, predeclared clarity and performance budgets, and physical
qualification. Do not promote maturity or close #196.

### Native bus voice ownership

`AudioMixRuntime` validates positions and mono format before requesting
native spatial nodes. Managed tokens distinguish a mix's nodes from other
game and contact nodes. Admission can retire only a lower-priority node from
the same mix, breaking equal-priority victim ties by stable numeric ID;
foreign-ID collisions reject without eviction. Same-ID updates keep their
original bus and priority; release before changing roles. A reset retires
owned nodes, clears dialogue attenuation and keeps authored user bus levels.
External teardown or ID reuse cannot let stale mix state alter foreign gain.
This addresses native admission/recovery, not physical loudness,
compression, callback deadlines or audible mixing qualification.
