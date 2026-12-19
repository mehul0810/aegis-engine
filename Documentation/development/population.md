# Population admission and recurring actions

`PopulationRoster` owns membership in one active window for [#83](https://github.com/mehul0810/aegis-engine/issues/83).
The game supplies stable IDs, target cells and changes. The roster caps active
membership at 4,096, applies a caller-selected density ceiling to each cell
and accepts at most 256 changes per tick. Lower limits are supported. A move
counts once. A full cell may exchange occupants in one atomic batch.

Use a serial owner. Apply at most one accepted batch per tick. Every ID
appears at most once across all three change lists. Only existing members may
move to a different cell or leave. Only absent IDs may enter. A rejected batch
consumes no tick. Retry with a smaller batch or different destinations. The
sorted `members` snapshot is for inspection. Use `count(in:)` and `cell(of:)`
for individual queries. Empty cells retain no entries.

The game still owns durable state, spawn selection, simulation handles,
relevance and collision checks. Stage a roster value alongside any related
changes and publish it only on success. Preserve handles on moves. Release
intersection reservations only after physical clearance.

For [#82](https://github.com/mehul0810/aegis-engine/issues/82), `PopulationRoutine`
samples up to 64 strictly increasing phase starts beginning at zero in a
positive tick period. Action IDs have game-defined meanings. Pass up to
16 absolute intervals for temporary overrides such as shelter or danger.
End ticks are exclusive. Higher priority wins and lower action ID resolves
ties. After expiry, sampling uses the current phase even after a long absence.
This chooses a desired action only. The caller checks reachability and owns
transition effects, memory and execution.

Run `swift test --filter PopulationTests`. The fixtures require identical
membership after reversed cell swaps, no partial changes on rejection, and
exact action IDs across interruptions, phase boundaries and a large tick gap.
Dense gameplay, navigation, full crowd behavior and hardware performance
remain separate gates.
