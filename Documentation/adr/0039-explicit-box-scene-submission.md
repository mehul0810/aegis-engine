# ADR 0039 — Explicit scene submission for the box path

The street renderer normally receives a snapshot of the sample game. Add an immutable input for an
explicit eye, target and box list. Both inputs use the same renderer, static layout and Metal draw
path. This lets a consumer submit dynamic geometry without simulating the sample player or vehicle.

Validate the camera direction, local coordinates and box parameters before accepting a snapshot.
Cap the list at 64 so its inline Metal data stays within 4 KiB. The renderer keeps its existing
projection and static layout. This path has no follow-camera state or temporal diagnostic support
and does not require an ECS. A return to the street path starts a fresh follow-camera session.

Tests exercise invalid inputs and exact, repeatable offscreen output from authored boxes and an
explicit camera. Generic mesh instances, stable entity identity, layered views and the native
consumer interface are later work.
