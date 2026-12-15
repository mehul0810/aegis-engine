# Cut-aligned cinematic playback

`AegisCore.CinematicTimeline` sequences at most 256 contiguous shots and
256 markers over ten minutes. Supply an integer PCM rate of 8,000 through
192,000 Hz. Each shot binds one camera and optional animation, audio and
dialogue IDs to one positive-length interval. All start on its first frame.
Missing bindings mean silence or no clip. The game owns resource lookup,
creative content, handle lifetime and the behavior for missing resources.
Preflight the IDs and lengths before replacing an active edit.

Drive `advance(to:)` with the absolute played PCM cursor, excluding buffered
audio and paused time. Use a simulation-derived cursor during silent shots.
Read `sample` after advancing. When the shot index changes, release previous
bindings and cut to the new camera. Use the same local frame for PCM offset,
`DialoguePlayback.seek(to:)` and `FacialPerformance.sample(audioFrame:sampleRate:ticksPerSecond:)`.
A jump across multiple shots needs only the final bindings. The caller
stops playback during pause or interruption and restores from the held
cursor before resuming. Pause retains a still, interruption hides the
sample, and completion unbinds every track.

Marker IDs must be unique and frames strictly increasing in the interval
(0, duration]. A successful advance delivers crossed markers in order once
per run, including any terminal marker. Consume the returned slice promptly
because it shares the marker array. Repeated frames deliver an empty slice.
Seeking while paused is allowed. Seeking forward consumes markers silently,
and seeking backward never rearms them. Skip silently consumes all remaining
markers. Restart rearms them all and returns to zero. Both actions preserve
pause and interruption flags. Advance rejects backwards movement, pause and
interruption. Seek rejects interruption. Both reject out-of-range frames
without mutation. The cursor is value-owned, so keep a single authoritative
copy for side effects.

Sampling uses binary search. One jump walks at most 256 markers. The
`logicalBytes` count covers shot, end-frame and marker element storage.
It excludes allocator overhead, client data and external media.

## Regression and measurement

Run `swift test -j 2 --filter CinematicTimelineTests`. The frozen reference
is 48,000 PCM frames with a cut at 24,000 and events at the cut and end.
Require exact boundary frames, recovery without duplicate markers and
identical replay after restart. Test the maximum burst separately. Allow
64 KiB for logical element storage. The engine-owned SwiftPM client measures
120 updates of 400 frames with a p95 below 1 ms including localized cue
creation and facial sampling. It advances a synthetic cursor. It cannot
establish device synchronization, camera image quality or an independently
authored consumer. Crossfades, overlapping tracks and branching are outside
this edit-list contract.
