# ADR 0198: Share bounded surface wave and diffuse lighting functions

The Metal library provides an analytic wave slope attenuated by the pixel
footprint and a linear two-hemisphere irradiance approximation. A consumer
chooses its wave spectrum, local coordinate origin, sky visibility and
incident ground radiance. Nonfinite inputs return zero. Finite radiance and visibility clamp. The functions require
no new textures or persistent history. These are shading approximations.
Neither computes fluid transport, scene visibility or global illumination.
