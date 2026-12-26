# Generation-scoped resident cue runtime (#69)

AudioCueRuntime is an opt-in synchronous game-side owner built on the
existing AudioCueMixer. The game supplies a catalog of up to 64 already
validated resident short mono clips, bounded by a caller logical byte
grant (hard cap 12,288,000 bytes). The existing Clip contract validates
48 kHz, length and normalized values. The caller owns decoded input,
disk/stream work and any shared physical residency budget before
constructing the catalog. Active voice byte counts remain logical
borrowed clip accounting, not measured allocation.

A pending event carries nonzero monotonically increasing sequence and
generation, existing validated SpatialAudioCue or bounded stereo gains,
priority and bus/importance. The queue holds at most 64 events. A fully
valid event consumes its sequence even if pressure refuses it. At
capacity, strictly higher priority replaces the oldest lowest-priority
pending event. Draining a bounded FIFO batch uses the existing voice
admission policy. No second voice allocator, playback clock or mix
solver is added. Malformed, missing and stale inputs do not consume
sequence or alter pending voices. The caller owns listener/source
transforms, spatial occlusion queries and accepted event time.

Pause preserves admitted mixer cursors and drops not-yet-admitted events;
resume never replays those events. Disconnect clears voices, pending
events and catalog references. Reconnect must use a newer generation
and supplied catalog, invalidating every old event even if numeric clip
IDs are reused. Existing bus levels survive mixer retirement. Close
is terminal and idempotent. Inactive render pulls do not allocate or
advance time. Single-executor synchronous use only; no realtime callback,
device lifecycle implementation, streaming or dynamic music is implied.

Regression source covers bounded catalog and queue admission, priority
replacement and independent existing mixer pressure, invalid sequence/
placement, pause/resume, stale generation, resource teardown/recovery
and user levels. Numeric fixture clips are silence; no authored audio
is bundled. Tests/builds were not executed for this draft. The native
backend, streaming/decode queues and deadlines, actual room filter and
moving-source integration, device output and recovery, independent
consumer and declared hardware/callback/underrun/listening measurements
remain open under #69. No capability promotion.

### Native contact-source ownership

`ContactAudioBridge` bounds its admitted source records to the attached
engine's voice cap. A bridge reserves a voice under a distinct lifetime token,
and acquisition, updates and release share the engine lock. An active voice
with the same source ID but different ownership cannot be used or released by
the bridge. `release` retires a single bridge-owned source; `reset` retires the
whole bridge-owned cohort (including cooldown state), without affecting other
voices. The caller should invoke reset for route teardown and after output
restart. If external code removes and reuses an ID, the stale bridge's attempt
fails closed. Existing bridge-owned nodes reject a buffer whose format does
not match the established connection; stopped output rejects buffered
one-shots instead of queuing stale contacts. No live device or callback
qualification is implied; the proposed regression source covers ownership,
reset, external reuse and recovery.
