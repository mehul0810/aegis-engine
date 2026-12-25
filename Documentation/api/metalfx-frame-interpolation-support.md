# Frame interpolation capability facts

NativeHardwareReport queries the distinct MetalFX interpolation device support
and Metal 4 FX support APIs on macOS 26 and newer. On earlier OS versions or
without a device the support facts are unknown; API availability is represented
separately. The schema-2 report optionally includes the two Boolean fields
when queried, while existing reports remain valid. Selector facts identify
capability, not command queue admission or verified frame generation.

The default renderer and presentation path remain unchanged. This does not
create interpolator resources, schedule generated frames, enable a presentation
mode, or infer support from an Apple Silicon marketing name. Actual generated
frame separation, HUD composition, history resets, latency, artifact review,
and physical device performance qualification remain required.

Apple API reference:
- https://developer.apple.com/documentation/metalfx/mtlfxframeinterpolatordescriptor/supportsdevice(_:)
- https://developer.apple.com/documentation/metalfx/mtlfxframeinterpolatordescriptor/supportsmetal4fx(_:)
