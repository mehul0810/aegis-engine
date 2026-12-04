# ADR 0081: Rectangular opening diffuse visibility

## Decision

Provide a CPU reference for the normalized Lambertian integral over the visible
solid angle of a double-sided rectangular opening. The caller specifies the
center, two orthogonal half axes, receiver position and receiving unit normal.
The result excludes scene blockers. Callers choose when to evaluate or cache it.

Subtract the receiver position in Double precision before adding the half axes.
Clip the rectangle against the receiver's tangent plane, then sum its oriented
spherical edge angles. Dividing the magnitude of the edge sum by 2π yields the
normalized cosine-weighted solid angle. The clipped polygon has at most five
vertices in exact arithmetic. Six inline slots accommodate rounded corner-sign
patterns. Invalid inputs and coplanar receiver queries return zero.

## Evidence and limitations

`RectangularLightOpeningTests` independently integrates the area-domain form
factor with midpoint sampling, including a horizon-clipped opening. It also
checks both sides, rotations, translations and malformed inputs. The result is
an unoccluded geometric reference. It does not solve interreflection, material
transport, visibility through arbitrary blockers or temporal lighting changes.
