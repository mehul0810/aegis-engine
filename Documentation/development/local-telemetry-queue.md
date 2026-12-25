# Optional privacy-minimized local telemetry

Issue [#182](https://github.com/mehul0810/aegis-engine/issues/182) |
Implementation candidate, not qualified.

Existing engine diagnostics, local failure receipts and physical capture
tools remain independent. LocalTelemetryQueue is an additional optional
in-memory review queue. It does not observe a running engine, collect from
a device or receive automatic callbacks. No uploader, export file, network
service, persistent storage, identifiers, permission UI or default enabled
setting is added.

## Consent and ownership

A game owns the consent UI and policy. Construct a queue on a single serial
owner, then call beginLocalRecording only after its affirmative, local opt-in.
Construction and diagnostics access alone do not activate it. The opaque
consent value is scoped to the one active queue recording period, not an
account/installation ID; another queue's token, a stale token or withdrawal
refuses record and review operations. A repeated enable call does not renew
or extend existing ownership. No background work starts automatically.

The owner supplies monotonic elapsed seconds, not wall-clock/calendar time;
queue age is internal only and never included in review records. Call expire
while recording, before a background transition or periodically on the
existing serial owner, with a nondecreasing clock. Every successful append
or snapshot also expires entries aged at least the configured retention.
Withdraw immediately if suspending without a clock tick, the owner cannot
ensure retention, or consent is revoked. Time regression is rejected
without changing the prior accepted queue. There is no new background
timer, so expired references may remain until the next owner operation
unless the owner withdraws or ticks as required.

Withdrawal invalidates the active token and releases all owned record and
expiry references. A subsequent explicit opt-in starts empty. It does not
promise secure erasure of allocator memory or erase a previously returned
caller-owned snapshot. The game must discard any retained local copies on
withdrawal; this API has no disk, transport, upload, or other destination
to purge. Do not treat a local review snapshot as upload consent.

## Schema 1

Only fixed typed records derived from the engine's existing metrics are
accepted; no arbitrary metadata dictionaries or dynamic error descriptions.
The public snapshot is version 1 and contains records in oldest-first order.
It has no exact timestamps or consent token.

* FrameStatistics produces three coarse categories: sample-count band
  (0, 1–7, 8–31, 32–127, 128+), p95 latency band (<16.7, <33.4, <50,
  <100, 100+ ms), and over-budget sample ratio (0, <10%, <25%, <50%, 50%+).
  It retains no raw frame trace, exact budget, resolution, hardware or route.
* EngineJobSystemMetrics produces only coarse queued/running count and
  cumulative failure/refusal bands. These are snapshots of counters, not
  event rates. Exact timing, bytes, job IDs and dependency identities
  are discarded.
* Faults use a fixed category taxonomy: lifecycle rejected, resource
  refused, dependency failed, internal contract, GPU operation failed.
  Existing runtime/scheduler typed errors are mapped without their
  associated IDs, limits, operation names or text.

No arbitrary caller string, user data, paths, IP, machine ID, OS/device model,
location, account, session identifiers or raw errors are retained. Even these
minimized categories can reflect operational patterns; they are not a
formal anonymity guarantee. Preserve all user-visible choices and separate
existing local diagnostics from optional telemetry.

Capacity is caller-selected within 1–1,024 records; retention is 1–86,400
seconds. The ring allocates only on explicit enable, appends in bounded
storage, evicts oldest at capacity, reports eviction, and refuses invalid
input or stale clocks. No file write or configuration source is introduced.
Snapshot construction is proportional to retained record count and must
occur off real-time callbacks. Malformed job counters are refused before
recording. There is no untrusted serialized telemetry decoder or imported
event format in this slice.

The added synthetic regression source covers disabled/foreign/stale tokens,
renewal after withdrawal, bounded FIFO eviction, exact expiry, clock
regression and overflow-safe age, coarse schema/redaction and malformed
counters. No tests/builds were executed for this draft. Integration still
requires a pinned independent consumer, affirmative UI, lifecycle retention
ticks, snapshot ownership/withdrawal review, frozen memory/time budgets and
privacy acceptance. No actual user data was collected; no capability
promotion or public privacy policy change is implied.
