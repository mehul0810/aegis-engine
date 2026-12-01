# Street scene packs

The lab accepts bounded, data-only JSON. V1 keeps all building footprints solid. V2 can add up to eight simple, ground-floor walkable rooms by referencing a unique zero-based index in `buildings`.

    "version": 2,
    "interiors": [{ "building": 0, "doorCenter": 7, "doorWidth": 2.4 }]

A doorway faces the road at x=0, and its center and width are expressed in meters along z (positive z is the second JSON coordinate). The decoder rejects out-of-range or duplicate references, blocked door approaches, overlapping footprints for rooms, and invalid dimensions. Pedestrian collision and geometry use the same five wall segments. The doorway lintel and roof are rendering geometry only; there is no vertical movement in the current lab. Vehicle collision treats the full footprint as solid.

This is a testable interior seam, not a production building format. Multi-room buildings, doors that open, elevations, navmesh, materials and lighting are separate work.

The Core `StreetInterior` also has a separate programmatic initializer with an explicit
`Facing` (`lowX`, `highX`, `lowZ`, or `highZ`). Its door center is the world Z
coordinate for X walls and world X coordinate for Z walls. It supplies the same
five axis-aligned collision walls to `StreetLayout`; it does not add oriented
rooms to the StreetPack wire format or make the street-lab renderer a general
interior renderer. The older initializer and `facingNegativeX` remain for the
street-lab convention; use `facing` when handling arbitrary orientations. Wall
thickness and door openings must be representable at the supplied Float scale.
