# ADR 0194: Section correction and reflected emitter coverage

## Decision

Keep pose weights and scene lighting in the consumer. Offer two opt-in
Metal functions for projected cross-section offsets and angular coverage
of a circular light. Clamp section changes to 50 mm, preserve axial length
and return zero for invalid or degenerate inputs. Coverage uses a soft
edge in cosine space. Callers supply visibility, intensity and a filtered
angular width. These helpers neither enforce contact nor trace visibility.
