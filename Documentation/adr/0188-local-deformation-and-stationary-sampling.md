# ADR 0188: Share local bend, illumination and stationary sample functions

## Decision

Use the opt-in surface library for circular bending with a tangent extension,
a thin-region diffuse approximation and a finite point source feeding the
existing diffuse patch model. Scene scale, anatomy, emitters and occluders
remain caller inputs. The bend uses metres and radians in a local plane.

A color similarity gate combines just two raw scene-linear samples from
opposite subpixel offsets. The caller must reject camera changes, cuts,
viewport changes and discontinuities. This limited filter has no velocity
or depth input and can blend moving surfaces of similar color. It leaves
the velocity-based and MetalFX paths unchanged. No new qualification.
