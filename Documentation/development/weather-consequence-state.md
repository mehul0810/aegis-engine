# Bounded weather consequence updates (#17)

WeatherConsequenceState is the shared game-owned rain/fog/wind and
wetness value consumed by traction, haze, ambience and shelter bias.
The existing step API rejects nonfinite input atomically (returning the
prior value), retains clamping for finite targets and evaluates moisture
integration in Double. Wetness moves toward the chosen rain equilibrium
without crossing it, so steady conditions no longer alternate wet/dry
directions. Finite extreme steps saturate without nonfinite output.
Negative finite durations keep the existing zero-duration semantics.
This remains a scalar response, not a surface-specific water simulation;
the existing receiver exposure, shelter and surface moisture systems
own local effects. Regression source covers invalid inputs, equilibrium,
and extreme finite durations/wind. No build, runtime or independent
consumer qualification was performed in this pass.
