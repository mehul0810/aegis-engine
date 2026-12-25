# Shared accepted-time environment timeline (#17)

The existing EnvironmentTransition remains the version-1 interpolator.
EnvironmentTimeline composes up to 32 validated contiguous authored legs,
each at most one day, with a game-owned revision. Hold retains the final
weather while the day clock advances. Weather-only repeat requires the
last endpoint to equal the initial state, avoiding a weather discontinuity
at the period boundary. Daylight derives independently from total accepted
simulation milliseconds. Repeated events do not restart the solar clock.

Read a single immutable EnvironmentFrame at the accepted logical tick and
share it with environment consumers. It includes the current weather,
day phase and absolute accepted elapsed milliseconds; SI wind conversion
is available for existing VehicleAerodynamics inputs. Receiver moisture,
weather view, ambience and foliage placement offer compatible frame
overloads. WaterSurface and ShorelineWaterField use the same frame for
wave phase and tide, including its next day millisecond (without overflow
at UInt64.max). The old transition/time APIs forward to that same path.
Existing interaction, wind, fog and audio models remain unchanged.

A host owns elapsed integration, replay revision, placement/sectors,
physics tick timing and the accepted interval seconds for stateful
consumers. The clock is pure at any elapsed value; seeking it does not
rewind a previously advanced view, surface or game state. Restore those
owners separately or explicitly cut/reconstruct as appropriate. This
does not allocate resources or introduce another runtime scheduler.
Use a common authored revision and accepted time across consumers.

Regression source checks leg endpoints, midnight, repeated weather with
continuous day clock, invalid limits, extreme-time replay and shared
water/receiver/view outputs against the legacy transition. No tests were
run. #17 remains open for a pinned independent gameplay consumer using
one authoritative timeline across actual rendering, physics and audio,
matched dry/wet/low-visibility captures and physical performance/parity.
No capability promotion follows from the added implementation.
