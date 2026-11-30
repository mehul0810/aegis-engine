# ADR 0034 — Bounded dependencies for the serial offscreen frame

The street benchmark manually sequences scene rendering, optional HDR-to-SDR resolution and optional
readback. Validate this outer sequence once before allocating its targets and use the resulting order
in the timed and captured routes. The native host and the street renderer's internal passes keep their
existing ordering.

The package plan accepts up to 16 passes and 32 resources. The caller specifies order. Dependencies
validate by requiring each read to follow a writer or refer to a read-only import. Reject duplicate
passes, ambiguous access, and multiple writers. Report the inclusive first and last use for each resource
within the encoded command buffer. These indices do not describe completion on the GPU.

Tests assert the four offscreen variants and reject invalid or oversized plans. A Metal regression
compares the scheduled and direct encodes byte for byte with matched SDR and HDR captures. Resource
binding, transient storage, reuse across overlapping frames and generic scene submission need separate
contracts before adoption.
