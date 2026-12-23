# ADR 0260 — Stage game state until a native scene is accepted

## Context

The public native street scene callback can mutate game-owned state before
the session validates its returned mesh handles or skinned pose. A rejected
candidate retains the old snapshot but cannot undo those mutations. Existing
consumers may depend on that callback's behavior and exact engine pin.

## Decision

Add distinctly named opt-in factories for rigid and skinned staged updates.
The stage callback prepares a candidate and a nonthrowing main-actor commit.
The session validates the candidate against installed resources and, for a
skinned frame, its skin and palette. It installs accepted scene values and
then invokes the commit once while the existing reentrancy guard remains held.
Nil or rejected proposals invoke no commit. A skinned holding proposal may
commit a control-only change with an identical frame and reports unchanged.
Keep legacy initializers and callback semantics intact.

## Limits and alternatives

This contract assumes staging itself does not publish state or effects. It
does not roll back GPU work, later presentation failures, durable writes or
external messages. Diagnostic replay already consumes its input before scene
admission; rejection does not retry it automatically. A staged CPU callback
does not replace the separate atomic sector-generation or persistence APIs.
Changing legacy callback behavior would break existing games, while silently
rolling back arbitrary callback side effects is not possible.

## Validation

Exercise missing and removed handles, invalid skin and palette, nil proposals,
control-only holds, valid retry and reentrant stage/commit. Run the diagnostic
rig's native entry point and existing regression checks. This does not qualify
an independently pinned game, physical presentation or production SDK.
