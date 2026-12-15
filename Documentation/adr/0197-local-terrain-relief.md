# ADR 0197: Sample relief in a shared local frame

An outdoor consumer needs authored landforms and repeatable variation across
sector boundaries. AegisCore supplies a signed elliptical offset and seeded
value noise with at most six octaves. The caller owns the origin, spacing,
amplitudes, masks, water levels and road cuts. Invalid samples return nil.
The noise bound applies to each octave's local lattice. It imposes no world
extent. Use the same frame for adjoining tiles and their derivative halos.
These functions do not solve mixed LOD corners or terrain streaming (#78).
