# ADR 0171: Make wet reflections and pedestrian decisions opt-in

## Status

Experimental work toward #84 and #82. The renderer and simulation remain
independent. Both samples consume the existing snapshot host.

## Context

The weather fixture reduced roughness for all rain-exposed materials. A rough
substrate and the water above it can respond differently to the same light.
The interaction fixture also needed a way for a bystander to respond after
the brief event that attracted attention had ended.

## Decision

### Wet surfaces

Set SceneAtmosphere.reflectsWetSurfaces to enable a water layer on
metallic-roughness snapshot surfaces. Coverage scales with upward normal
and wetness. Use the existing GGX specular evaluation with water reflectance
0.0204 at normal incidence. Attenuate direct light entering and leaving the
substrate. Blend distant haze color by view Fresnel and reflected elevation.
The native host can separately clear the background to the haze color with
usesHazeBackground. Both switches default off.

The fixed weather sample creates a single 512 by 448 paving texture at load
time. Its contact darkening assumes the two display objects remain stationary.
It is unsuitable for moving actors. Haze color approximates distant illumination.
There are no reflected scene objects, moving cloud maps or dynamic contact shadows
in this technique.

### Perception and navigation

Build [NPCNavigationGrid](../../Sources/Core/NPCDecision.swift) on load and
replace it with a new revision when obstacles change. Precompute regions using
the same four neighbors as WalkabilityTile. This costs linear work at load and
allows the agent to prioritize reachable goals before running one path query.
A grid has at most 4,096 cells and 256 blockers. Each agent accepts at most 64
stimuli per tick and stores up to 32 expiring observations. Input IDs break
utility ties deterministically. A caller supplies sight occlusion, utility,
tick numbering and an expansion budget. Unloading invalidates the path.
Drop the agent value when it despawns.

The sample projects the moving object onto a safe walkway. A launch is audible
once. Motion can refresh a sight observation while the sphere does not block
the view. The pedestrian turns, waits twelve ticks before walking, investigates
and returns after losing interest. The six-part figure is a visual diagnostic.
There is no learned model, social simulation, general navigation mesh generation
or crowd avoidance.

## Verification

Run the release aegis-demo with --snapshot-weather-check to compare identical
storm conditions with and without the water layer, repeat the storm frame and
verify recovery to the original dry frame. Set AEGIS_WEATHER_EVIDENCE_DIR to
an existing empty folder to retain clear.png, control.png and storm.png.
[Metal tests](../../Tests/Rendering/SceneEnvironmentTests.swift) compare the
linear response with an independent Fresnel calculation.

Run --snapshot-interaction-check for repeated 1,800-tick replays and
--snapshot-interaction-metal-check for matched frames with and without the
pedestrian. [Decision tests](../../Tests/Unit/NPCDecisionTests.swift) cover
occlusion, memory, blocked goals, route budgets, invalid scores and unload.
Independent consumer and representative hardware qualification remain open.
