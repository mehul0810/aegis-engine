# Managed local peer lobby (issue #153)

LocalPeerLobby is an optional host-owned coordinator for one two-peer local
lobby. It composes the existing RuntimeSession, LocalPeerSession and
LocalPacketQueue rather than introducing another identity, timer, packet
format or network abstraction. Existing direct users are unchanged.

On one trusted executor, start the owner with two distinct preapproved
LocalPeerIdentity objects, topic and timeout. Validation and the existing
RuntimeSession busy gate protect startup. Duplicate starts and failed
configuration do not replace current state. Join returns the underlying
unforgeable member reference. The same identity object can rejoin, but
the replacement receives a new member reference. Use status to inspect
the current lifecycle, logical tick, member count, accepted replica
value, and number of queued deliveries. Start generation is diagnostic
only, not an authorization token.

Publish and take use the existing fixed queue and scalar envelope.
An overflow consumes the issued tick, without evicting older deliveries.
The trusted host may delay, reorder or discard dequeued envelopes; receive
delegates original byte and membership checks to the existing session.
Neither the numeric identity label nor a captured stale packet can
authorize a new member.

Unlike the low-level lifecycle, the owner now clears the pending local
queue synchronously on successful leave, expiry of either member, or
stop, so a consumer cannot inadvertently retain a prior pair's mailbox
across reconnect or restart. A failed leave or backward clock change
does not drop valid queued data. Teardown is idempotent and closes the
underlying lobby before releasing the owner. Out-of-band retained packet
references remain consumer-owned and cannot reconcile into a fresh pair.
Start a new session before the logical clock or generation is exhausted.

This is strictly in-process trusted-host coordination. No network
connections, remote authentication, multi-user host migration, external
services, wire-level security, matchmaking or mandatory online resource
are added. Single-player callers need not create this object.

Added regression source exercises two approved clients, duplicate and
forged admissions, failed starts, stale membership, reconnect, both-peer
timeout, one-owner isolation, transport overflow, reordered/corrupted
delivery and idempotent teardown. Tests were not executed for this draft.
Independent pinned consumer integration and frozen workload/latency/
allocation bounds remain open under #153. No maturity promotion.
