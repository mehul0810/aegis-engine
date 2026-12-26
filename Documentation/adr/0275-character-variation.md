# ADR 0275: Recreate character controls from a stable actor ID

## Context

A game can load and retire actors in any order. Drawing the next random
value from one shared sequence would change faces when a cell loads
earlier, or when a different control is added. Selecting every feature
independently also breaks relationships an artist wants to preserve.

## Decision

Keep the integer [sampler](../../Sources/Core/CharacterVariation.swift)
in Core. Keep the base, named controls, ranges, character proportions and
application to the mesh in the caller. For V1, divide consecutive actor
numbers into blocks the size of a group's authored column count. Select
one column per actor by tracing its index backwards through a keyed
shuffle. Each group has its own order. Apply a signed residual from a
stable per-key stream. A group can use a single column for an independent
control, or zero spread to preserve a precise pairing.

The caller owns persistent, nonzero actor numbers. Keep a population
slot, replacement generation, display name and wardrobe separate from
the number identifying a design. Give a changed calibration a new
version. Treat changes to the V1 mixing, key encoding or permutation as
incompatible for regeneration. Preserve edited characters as explicit
project values bound to the cooked asset.

## Consequences

Sampling has bounded work and needs no resident cast or render device.
Validate authoring ranges once. Check a finished shape in its own rig and
provide an authored fallback if it cannot be fitted. Distribution across
a block does not guarantee different-looking faces or collision-free
designs. [Character Lab](../development/character-lab.md#recreate-an-editable-face)
exercises the mapping without changing the saved project format.
