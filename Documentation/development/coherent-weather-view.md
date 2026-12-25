# Coordinated weather view and height-fog fallback (#84)

SceneWeatherView is an opt-in CPU coordinator over SceneAtmosphereExposure,
SurfaceMoisture and SceneRainVolume. Its immutable sample supplies the
existing RenderSceneSnapshot atmosphere and precipitation fields; it does
not change the default renderer or introduce a weather clock, resource
ledger, particle allocator, sky shader or cloud simulator.

One view value uses the same accepted EnvironmentState as other game
systems. Pass total simulation milliseconds for the curtain phase and
accepted interval seconds for exposure integration. The state supplies
independent daylight, rain, wetness and wind. Game-owned outdoor exposure
and enclosure describe the viewing geometry. The existing exposure
controller smooths fog and, if no fixed receiver is supplied, its local
visual wetness. A physical SurfaceMoisture can be sampled instead for a
fixed world receiver; the camera neither advances, resets nor applies
shelter a second time to it. Camera cuts reset only view exposure history.
Render-film, wetness mask, haze background and skylight options are
preserved in the resulting SceneAtmosphere.

A curtain defines one bounded rectangular world volume with an authored
fall speed and wind response. Fall duration is rounded to whole
milliseconds; stable modulo phase uses accepted total time (including at
UInt64.max). Wind cm/s converts to m/s and scales by that duration, with
continuous component bounds respecting SceneRainVolume geometry.
Streaks are limited to the lesser of the configured and granted count;
zero grant disables rain rendering but cannot alter physical moisture,
wind or rainfall. An enclosed view, no curtain, or zero local rain
suppresses the rain volume immediately. Existing view masks and depth
tests still apply; with multiple cameras the consumer must choose
outdoor visibility masks for the one shared curtain. The game owns
actual doorway/roof geometry, collisions and precipitation region paths.

SceneHeightFog analytically integrates an exponential relative air density
above an authored reference altitude, and constant density below it,
along a finite straight path. Multiply the existing base extinction by
this mean density to obtain Beer–Lambert transmission. A chosen
representative path can supply a cheaper homogeneous coefficient to the
existing shader, while preserving the same haze-color and wetness/sky
presentation. It matches that path's extinction only: it is not
per-pixel height fog, light multiple scattering, volumetric cloud
formation, or a qualified physical sky. The game owns the representative
path and decides whether this optional approximation is appropriate.

The coordinator stages view integration and validates all derived values
before publishing new history. Malformed input or a failed fallback
retains the prior view state. Work is fixed per view (one analytic
profile, one curtain up to the existing 4,096 streak cap), and allocates
no GPU resources. Regression sources cover analytic reference
transmission, reverse path, indoor/doorway cut, wind and phase, render
pressure versus wetness, invalid late fallback rollback and construction
of the existing RenderSceneSnapshot from the prepared sample.
Tests/builds were not run. #84 remains open for full native
cloud/scattering/puddle rendering, moving-shot visual acceptance,
independent pinned consumer, geometric shelter/occlusion and physical
GPU/residency budgets. No capability promotion.
