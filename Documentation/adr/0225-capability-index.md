# ADR 0225: Separate capability discovery from reviewed evidence

## Decision

At `f787357` the v2 registry used 261,953 of 262,144 bytes. Forty-four
qualifications accounted for 216,219 canonical bytes. Additional approvals
would have forced unrelated descriptions out of the registry.

Use a compact [index](../development/capability-index.json) with one immutable
JSON record per digest. Preserve the schema 2 object for existing validator,
lab and inventory consumers. Resolve only the trusted index and its fixed
record directory. A malformed reference invalidates discovery. Changing an
approval creates a new digest. Preserve historical files and old revision pins.
The [contract](../development/capability-qualification-v1.md) describes the
read limits and compatibility export.

## Consequences

Migration retained all 51 entries and produced identical inventory output.
The old root file remains a frozen compatibility fixture. Clients tracking a
moving branch must switch to the validated loader or compatible CLI export.
The discovery index can grow independently of that fixture.

Families group related work under existing issues. Only individual scopes
carry levels. A refresh report uses the existing dependency graph and evidence
links to order review. It cannot attest to a new revision, authenticate a
reviewer or waive independent consumer or hardware evidence.
