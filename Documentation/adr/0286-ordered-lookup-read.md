# ADR 0286: Bind one compute reader to a current lookup update

## Decision

For [#155](https://github.com/mehul0810/aegis-engine/issues/155),
allow a caller to bind a single compute reader to an opaque update
from [HDRLightingLookupPass](../../Sources/Render/HDRLightingLookupPass.swift).
Use the existing [serial admission contract](../development/serial-compute-bindings.md)
for both operations. Keep the original texture-returning path for
render encoders and other consumers.

## Rationale

Two encoded writes can return the same texture object. Comparing texture
identity cannot tell a reader which update it would see. A one-use
dependency checks the issuing pass, its latest successful update and
the unsubmitted command. Weak references avoid extending command lifetime
or creating a cache of old versions. A successful legacy write also
supersedes a pending managed read. A rejected write changes nothing.

## Limits

Use one encoding owner with trusted shaders and tracked resources.
A command can contain an update even if its reader was refused. Discard
that command when the consumer cannot safely proceed. The caller owns
order, any raw aliases and draining submitted work. The
[offscreen comparison](../../Benchmarks/GPU/SerialComputeReport.swift)
uses a single queue and the shared resource budget. This adds no global
scheduler, cross-queue guarantee, new default path or maturity change.
