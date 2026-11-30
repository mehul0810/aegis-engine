# ADR 0025: Game-defined world coordinates

**Status:** Accepted as a math foundation.

## Context

AEGIS must not cap a game's total map area or absolute coordinate range. The lab's `StreetPack` remains a small fixed-route format, while future world systems need a way to preserve local precision when rendering or simulating content far from a game-selected origin. GPU and existing lab scene data use Float coordinates, which lose local detail as absolute positions grow.

## Decision

Add `WorldPosition`, an immutable finite absolute coordinate in metres represented as `SIMD3<Double>`. Callers can add a finite Double offset and convert the position relative to a nearby `WorldPosition` into `SIMD3<Float>`, but must provide the maximum per-axis local offset for that conversion. The local conversion bound is chosen per game/per frame and does not impose a global map extent. Invalid, overflowing, nonfinite, or out-of-budget conversions fail explicitly.

Use the existing `AegisCore` target. Do not introduce a fixed cell size, maximum map dimensions, or a new dependency before a real world-partitioning consumer establishes the required coordinate contract.

## Validation

Unit tests cover sub-metre relative offsets at trillion-metre absolute coordinates, offsets at quadrillion-metre coordinates, invalid and overflowing values, conversion budgets, and nonrepresentable deltas. The helper is isolated from the current StreetPack and renderer paths.

## Consequences and limits

This gives future game-configured world systems a tested scalar precision and origin-relative conversion primitive. It does not yet change existing simulation coordinates, renderer matrices, collision/navigation, asset placement, or streaming. Double precision is finite and gradually loses sub-metre precision at sufficiently large absolute values; a game that needs larger scales can layer a cell/offset representation on a future world API without treating this utility as the API or a map-size cap.
