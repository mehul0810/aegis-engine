# Transactional texture-detail groups (#101)

Use `TextureDetailResidency.publishGroup` to replace up to 16 independently
cooked mip suffixes of a material as one serial-owner transaction. Slots must
be unique and share the same Metal device and resource ledger. Every request
is checked against its slot before uploads; candidates are admitted one at a
time against the ledger while previous generations remain charged. A failed
upload, stale request or atomic retirement refusal preserves all old active
slots and request tokens. Only after all candidate allocations and old leases
can be safely retired does the transaction publish every replacement.

Acquire through `textures(for:command:)` on the same serial owner to bind the
coherent color/normal/scalar texture set. Completion holds every generation
through GPU command lifetime. Do not concurrently observe, publish, encode or
mutate any of these slots; this is serial-owner atomicity, not thread safety.
Caller owns validated source identity, externally resident data, map semantics,
conservative estimates and mutually consistent target detail. Individual slots
can still be published independently for unrelated maps.

Regression source covers duplicate, failed second map, preserved old bindings,
grouped acquisition and old material retirement with an in-flight command.
Physical upload/interleaving performance, quality and independently pinned
consumer traversal remain open. No tests or builds were run.
