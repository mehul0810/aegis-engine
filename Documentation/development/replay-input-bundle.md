# Experimental fixed-tick keyboard replay

`ReplayInputBundle` stores up to 36,000 ticks and 8,192 ordered keyboard
transitions, with at most 256 transitions per tick. A caller supplies a 20-byte
engine ID, 32-byte asset ID, rate from 1 to 240 ticks per second, tick count,
and a seed. IDs are opaque caller-owned values. They are equality checks, not
authentication. Do not put private data in them. The caller owns the binding
map, initial input state, simulation, fixed-step and overload policy.

The V1 binary format uses big-endian integers: `AEGRPL01`, engine ID, asset ID,
UInt16 tick rate, UInt32 tick count, UInt16 event count, UInt64 seed, then
seven bytes per event (UInt32 one-based tick, UInt16 key, UInt8 down flag),
followed by a 32-byte SHA-256 checksum over all preceding bytes.
There is no padding or trailing data. Encoded size is at most 57,452 bytes.
Decode requires matching expected IDs and validates the entire input before
returning a bundle. It rejects invalid lengths, flags, tick order and budgets.
The checksum detects accidental byte changes; it does not authenticate contents.
The cursor sends the current tick's transitions through `ActionInput.advance`
and advances empty ticks as well. Create a new cursor and input state to replay.
Consumers must serialize cursor ownership and must not feed a partial decode.

The focused `ReplayInputBundleTests` exercise round-trip, same-input replay,
edge delivery, mismatched IDs, truncation, trailing bytes, invalid flags,
ordering and per-tick refusal. This is an engine-only diagnostic input slice.
It does not record bindings, controller input, fixed-step overload decisions,
state checkpoints, images, divergence reports or a displayed session. It is
not a complete #91 defect bundle or independent game qualification.
