# ADR 0218: Reuse conservative clip planes per static pass

## Decision

Keep the existing interval test and add `StaticClipPlanes` for consumers
with many static batches sharing a transform. Form the six Metal clip
inequalities before computing box support. For example, a box with
x′ = x + 2 and w′ = x + 1 is entirely outside the right plane even when
the ranges of x′ and w′ overlap. No perspective division is required.

Build the planes once per pass using the actual world-to-clip transform.
Test only bounds that contain every transformed primitive in the same
space. Do not reuse camera results for light, depth or reflected views.
This is frustum rejection. Visibility behind other geometry requires
separate evidence.

Keep draws on initialization failure. Use Double for support and allow
for Float dot product error, coordinate flush to zero and cancellation.
Reject subnormal matrix coefficients at construction and retain boxes
where the Float transform could overflow. The API does not change the
default renderer or choose a hardware route.

## Verification

`StaticClipBoundsTests` exercises correlated coordinates, plane contact,
flush to zero, nonfinite values and comparison to eight transformed
corners. For each application also compare the exact rendered frames
against the unculled path before selecting this technique.
