# Service counter pickup

A driver parks at a street-side service counter, collects a pickup inside and returns to the parked vehicle. This is the proposed original route for [issue 16](https://github.com/mehul0810/aegis-engine/issues/16). Its opening test starts on foot at the curb so the doorway can be checked independently of vehicle handling.

## Playable route specification

Coordinates below are horizontal (x, z) in meters. The full run begins seated in a stationary vehicle near the street goal (1, −32), facing the service counter end of the block. The approach, parked exit, pickup and return form one continuous play session.

| Beat | Player action | Acceptance observation |
| --- | --- | --- |
| Park and exit | Drive to the bay near (1, 2), stop, exit and walk to the east curb (7, 7). | An exit attempt at driving speed leaves control in the vehicle. Once parked, control transfers to a pedestrian at a clear exit and the car stays in the bay. |
| Open and cross | Approach the street-facing opening centered at (10, 7). Use the bound interaction once at the closed door. | The closed door blocks passage. One press opens it, holding the button cannot toggle it twice, and walking crosses the threshold continuously. An out-of-reach press leaves the door closed. |
| Collect indoors | Walk into shade to the service point near (12.3, 7) and confirm pickup. | The outdoor-to-indoor lighting transition preserves a readable doorway and pickup prompt. The objective changes once and the camera stays on the player. |
| Return and restart | Walk back through the opening, re-enter the parked car to complete the objective, then restart. | The car remains parked until entry. Restart restores the starting vehicle, closed door, outdoor environment and uncollected pickup. A second run reaches the same checkpoints. |

## First headless checkpoint

From the repository root on macOS:

```sh
swift run --jobs 2 --force-resolved-versions aegis-demo --reference-walk-check
```

The check loads the bundled street layout, uses its car and building footprints, places the pedestrian at (7, 7), and gives the east building a static 2.4 m opening. The counter is a position target. The simulation receives one normalized control sample per fixed 1/60 s tick. Starting at tick 0, steer right for 45 ticks, walk forward for 56, continue for 40 and walk backward for 96. Other axes are neutral. The entire fixture takes 237 ticks. Reversing along the same path checks exit clearance.

The command emits four JSON records in one array. A missed checkpoint exits with an error. At ticks 0 and 237 the player must be within 0.05 m on each axis of the curb. At tick 101 the player center must occupy the doorway rectangle. At tick 141 the player must be within 0.1 m on each axis of (12.3, 7). Walking mode and the parked car position are checked at all four points. These observations cover a static opening in synthetic lab geometry.

## Remaining acceptance evidence

- Extend replay to park and exit through the existing vehicle simulation. For door state, pickup, restart and binding delivery, consume the reviewed consumer and input contracts from #15 and #34. Check keyboard and controller produce the same state sequence. Use direct walking inputs here. Future streamed walkability queries belong to #35.
- Verify provenance for representative vehicle, actor, facade and interior assets before visual review. For proposed golden views, look east from the curb, follow the player through the threshold, then look west from the service point toward daylight. Agree on camera transform, framing, lighting and output settings before freezing before/after captures.
- In manual play, check interaction labels follow the active binding, prompts remain legible in sun and shade, pickup status is understandable with sound off, and keyboard and controller can finish and restart. Release or disconnect a held control and verify movement stops. Check focus recovery, camera continuity and collisions on both sides of the doorway.
- Use #28's relocated package checks and #5's capture protocol on the available physical OS, device and display for the same build and route. Retain replay inputs, checkpoints, captures, pacing and memory logs, plus an independent review of controls, animation, rendering and streaming. Record each tested configuration separately. Verify the M1 Max 4K/60 goal and the base M1 4K/30 profile on their respective hardware before making those specific claims.

**Qualification decision: no-ship.** The full interactive route, representative art, visual comparisons and sustained physical runs remain open.
