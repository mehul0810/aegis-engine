# Bounded local incremental scene state (issue #152)

LocalSceneReplication extends the existing two-peer trusted in-process
LocalPeerSession path. No remote sockets, services, new authentication,
third-party protocols or deployment changes are introduced. It reuses the
original member references, topic, monotonic logical tick, and
one-publication-per-tick provenance gate. Use an exclusive LocalPeerSession
instance for this route; the scalar Int32 payload is an internal receipt
marker, not game state, so do not interleave scalar publishers. The
existing direct scalar API retains its behavior.

## State, interests and payload

The authority selects a peer-specific bounded subset of game-owned
scene values. State holds at most 64 unique nonzero UInt64 keys with
signed Int32 values, in canonical key order. Keys may identify
consumer-defined object/attribute slots; they are not pointers or
commands. The cap bounds the replicated interest window and not the
number of objects or total extent of a game world.

The version 2 payload begins with 24 big-endian bytes:

- version UInt8, kind UInt8 (0 full, 1 incremental);
- subscribed topic UInt32, accepted simulation tick UInt64, base tick
  UInt64 (zero for a full payload, which has no base);
- operation count UInt16.

Each operation occupies 13 bytes: kind UInt8 (0 set, 1 remove), key
UInt64, value Int32 (zero reserved for removal in an incremental frame).
Keys are strictly increasing. Full frames contain only sets and replace
the entire selected interest window, including absent keys. Incremental
frames update and remove keys from the exact identified authoritative
base, never from speculative state. A decoder permits at most 128
operations and 1,688 bytes; the publisher prefers a full payload whenever
a delta is not smaller, so its current maximum is 856 scene bytes. Every
payload is attached to the existing immutable 17-byte local envelope.
These are descriptive logical byte counts, not measured bandwidth.

LocalScenePacketQueue retains at most four envelopes (conservative
scene payload budget 6,752 bytes, excluding original receipts and object
overhead). Enqueue on overflow throws without evicting older valid
payloads; publication has already consumed the tick. Take any admitted
index for testing delay/reorder or discard the packet to simulate loss.
On member leave, expiry, or close, the trusted host must clear its
queue as for LocalPacketQueue. Out-of-band retained packets cannot pass
the original member provenance checks. No remote wire-level security
or protection from untrusted executable code is implied.

## Reconciliation and recovery

The first publish and a pair with no authoritative receipt send full
state. Subsequent deltas reference the last issued state, so a lost
delta can block its descendants. Call forceFull on a later tick to
recover; a full snapshot tolerates gaps. Small changes usually reduce
payload length, while large interest changes prefer replacement. A
missing-base rejection does not consume the receive tick, so delivery
of a still-authorized base permits reattempting its descendant. A
newer full receipt makes older candidates stale.

The wrapper first applies the underlying read-only member and receipt
provenance check, then bounds the payload and checks version, exact
bytes, count, keys, operation shape, topic, issued tick and base.
It stages all changes into a bounded temporary map and commits only
after a complete valid state exists. No operation is interpreted as
an action or external side effect. Speculation is allowed after a
valid baseline and exposed separately; a failed delivery preserves
it, and the next authoritative receipt replaces it. When the
underlying session loses membership or closes, confirmed and
predicted values become inaccessible immediately. After reconnect a
fresh full frame is necessary and old envelopes remain unauthorized.

Use on the host's single serialized executor. The game owns interest
selection, tick scheduling, independent pinned consumer, queue
ownership and optional adapters. This intentionally does not implement
remote transport, compression, rewind/replay of gameplay side effects,
client authority, encryption, acknowledgement routing or latency
compensation.

Regression source adds interest additions/removals, extreme values,
canonical bytes, bad version/content, wrong member/topic, stale/replayed
packets, lost delta and full repair, prediction rollback, reconnect,
independent queue overflow, order and bounded data. Tests were not
executed for this draft. Issue #152 remains open for independent
pinned consumer integration, broader transport/fault qualification and
frozen bandwidth, allocation, latency and correctness measurements.
No capability promotion follows from implementation.

Optional `recoverUnconfirmed: true` repairs an outstanding unconfirmed
issuance by automatically choosing a full frame on the next publish.
This permits either loss or delayed/reordered delivery of its predecessor,
without extending chains of missing delta baselines. Once the last issued
frame is confirmed, incremental generation resumes. It uses no extra queue,
wire fields, or state history; size and authority admission limits are
unchanged. It intentionally trades bandwidth for recovery in the existing
trusted single-owner local transport, not remote network acknowledgement
semantics. The default retains the prior explicit forceFull policy. New
regression source covers lost/delayed issuance followed by independent
recovery, stale rejection, and return to a compact delta; not executed.
