# Optional controller feedback

Implementation slice under [#173](https://github.com/mehul0810/aegis-engine/issues/173).
Existing `NativeSceneInput` owns admitted Game Controller extended-profile
slots and their connection/focus lifecycle. Its new optional `feedback` adapter
registers only actual controllers advertising the default haptics locality.
No controller ID assumptions or host-device haptic capability probes are used.

Game-owned `ControllerFeedbackPulse` is a finite transient tactile intensity
and sharpness in [0,1]. It is not sound or gameplay state. Haptics are muted by
default; opt in with a user-controlled gain. Invalid gain leaves settings
unchanged, and a changed setting immediately stops prepared engines. If a
connected slot is capable, obtain its connection-scoped target, call
`prepare` at an explicit lifecycle boundary outside the frame loop, then
submit transient pulses to that target as needed. Preparation may synchronously
start an engine; no per-frame engine creation or start is performed. Unready,
unsupported, disabled, throttled or failed submissions have explicit outcomes.
The game must retain its non-haptic feedback path.

The adapter retains at most four slot records, one prepared engine and one
transient player per admitted controller. It submits at most one pulse attempt
per target per 100 ms of monotonic host time, with no background cue queue.
Engine preparation attempts per connection are capped at one per 250 ms.
It only creates haptic-transient patterns (no audio resource or audio event).
Disconnect, host stop, focus loss, input overflow and gain changes drop the
prepared engine and stop its player. Reset/stopped callbacks relinquish only
the matching preparation, rejecting stale callbacks on reconnect or reprepare.
Recovery requires explicit preparation; a reused slot receives a new target.
A submitted outcome means the native API accepted it, not physical onset.

Native API references: Apple
[GCDeviceHaptics](https://developer.apple.com/documentation/gamecontroller/gcdevicehaptics),
[createEngine(withLocality:)](https://developer.apple.com/documentation/gamecontroller/gcdevicehaptics/createengine(withlocality:)),
[CHHapticEngine](https://developer.apple.com/documentation/corehaptics/chhapticengine),
[transient patterns](https://developer.apple.com/documentation/corehaptics/playing-a-single-tap-haptic-pattern).
Controller support is determined through supportedLocalities, not the engine's
host-device capability result.

Software regression source uses an injected driver and clock (no physical
controller/haptic playback) to check opt-in, capability tokens, cooldown,
failure, disconnect, stale callbacks, focus and overflow teardown. Suggested
host command: `swift test --filter NativeControllerFeedbackTests`.
No tests/build executed for this draft. Exact macOS target compilation,
supported physical controller playback/latency, reconnect, focus interruption,
device-specific power cost, and independently pinned consumer evidence remain
outstanding. No production qualification is claimed.
