# Scoped replay defect observation envelope

Issue [#91](https://github.com/mehul0810/aegis-engine/issues/91) — implementation
candidate, not qualification.

ReplayDefectEvidence wraps the existing checksummed ReplaySession
format. It does not replace its virtual input stream, engine/asset identities,
seed, fixed-step schedule, overload decisions or state checkpoint comparator.
Consumers retain their own initial state and replay input lifecycle.

Supply explicitly authorized, tightly packed RGBA8 bytes from a declared
bounded rectangular crop and the same exact frame schedule. Capture scope IDs
are consumer-owned numeric codes. The crop, output size, format and
headless/displayed readback mode must match; a changed combination is an
incompatible comparison, not a pixel change. SHA-256 fingerprints exact bytes
with no visual tolerance. Pixel buffers, image files, paths, prompts, or
dynamic descriptions are not retained. Displayed-readback labeling is an
adapter-provided description, **not evidence of physical presentation**;
retain the existing #5 capture procedure for physical measurements. Digests
can still identify known content, and state checkpoints remain the
consumer's responsibility: never include private assets or identifying data
in a public bundle.

Trace codes are stable game-defined numeric subsystem/event identifiers,
not raw event payloads. A simulation event's tick must occur in its declared
frame's accepted tick interval. Presentation trace events use the frame-end
tick (including zero-tick frames). Per-frame ordinals start at zero and are
contiguous in an expected bundle, ordered by simulation before presentation.
Observed traces may have ordinal gaps so missing evidence is reported.
Neither the API nor its codec collects traces automatically.

Compare against a restarted replay of the exact wrapped session. State
differences reuse ReplaySession.compare. Image and trace comparison identifies
their first mismatched key, then the combined report selects the first
frame/tick (state before trace before image on a tie). Reports expose only
the mismatched family, kind, frame/tick and stable subsystem/scope/ordinal,
never raw values, pixel digests or trace payloads. Missing and unexpected
observations remain divergences; compare all expected scopes, not a subset.

Format AEGDEF01 (big-endian fields; no trailing payload):
8-byte magic, 4-byte wrapped-session length, 2-byte capture count, 2-byte
trace count, original ReplaySession bytes, fixed capture records, fixed
trace records, 32-byte SHA-256 over all preceding bytes. Capture records:
4-byte frame, 2-byte scope, one-byte mode and format, six 2-byte output/crop
geometry values, 32-byte digest. Trace records: 4-byte frame and tick, 2-byte
ordinal/subsystem/code, one-byte phase. Validate complete input length,
checksum, exact inner identities, record limits, ordering, crop bounds
and frame/tick compatibility before returning a record. Checksums detect
corruption, not malicious re-signing; caller supplies trusted provenance.

Maximum crop is 262,144 pixels (1 MiB tightly packed bytes), output axis
16,384, up to 256 captures, 4,096 trace events, and 3 MiB encoded envelope.
The inner ReplaySession's own limits still apply. Hashing captures and
selecting their schedule is off real-time paths, with caller-owned readback
admission, memory and duration limits; this API does not create or retain
GPU resources. Refusal leaves the caller's live session unchanged.

## Opt-in recording

Call `ReplayDefectEvidence.record(enabled:session:requests:traces:readback:)`
off the render thread with an authorized schedule ordered by frame then scope.
Disabled recording returns nil without invoking readback. Enabled recording
requires at least one capture or trace. The schedule and expected traces are
validated before any readback. The synchronous callback supplies one tightly
packed crop at a time. Return nil to cancel or signal unavailable pixels.
Nil or incorrect byte counts throw `RecordingFailure.readback`, stop later
requests and discard all partial observations. Retry with a fresh call.
The caller must release its own resources on every path and bound callback
latency. Disabling this helper cannot undo work already done by the caller.
This helper neither starts a renderer nor verifies the declared capture mode.

Regression source includes synthetic crop and trace values, zero-step
frames, round-trip, first mismatch, malformed record and corruption controls.
Native readback integration,
restarted independent consumer with authorized defect route, image tolerance
and scope selection, physical presentation and measured overhead remain
outstanding. No capability promotion or closure.

Record admission also supports an explicit cumulative readback/hash byte
ceiling, from zero to the legacy maximum 256 MiB. The schedule is rejected
before invoking any readback if its exact tightly packed RGBA8 byte total
exceeds that ceiling. The optional cooperative cancellation check runs at
admission and before/after each callback: cancellation rejects the whole
record without returning partial evidence. A callback must still bound
its own actual resource usage and check cancellation during long reads;
neither callback time nor GPU retention is intrinsically controlled by
this synchronous helper. Defaults retain prior behavior. Regression
source covers refusal before readback, mid-record cancellation and an
exact-budget retry, not executed.
