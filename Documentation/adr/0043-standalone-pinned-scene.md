# ADR 0043 — Keep the pinned consumer outside the root package

Ship the static scene consumer as a standalone SwiftPM package under `Samples/PinnedScene`.
It resolves one reviewed AEGIS commit from GitHub and uses only public package products.
The root build remains independent of the sample's remote dependency.

The sample has an original, bundled version 1 scene fixture and two V5 mesh packs. Its loader
accepts only the bundled asset slots and checks resource, transform and camera data before
opening a window. Headless inspection reports the registered and placed resources and the
estimated logical upload bytes. The native smoke is a separate command.

A copy in a fresh directory built using the exact remote pin, passed headless inspection, and
presented three Metal drawables on the M1 Max. This is static scene integration evidence.
A general asset loader, game-owned update loop, packaging and independent production acceptance
remain separate.
