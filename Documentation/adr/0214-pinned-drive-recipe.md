# ADR 0214: Generate one headless route from a data-only brief

Keep the existing clean-room driving route and its original SwiftPM compatibility
pin. Add an opt-in [recipe](../development/clean-room-recipe.md) for a separate
package using a newer exact engine revision that supports scene decoding.
Only that package defines `AUTHORED_GOAL`. Both compile the same controls,
layout and objective checks.

A recipe changes one marker in a game-owned scene through `aegis-scene edit-v1`.
The marker's local Z position determines the driving objective at launch. Inputs
cannot select code, dependencies, asset paths or subprocesses. The developer
supplies the trusted CLI and runs builds separately. This keeps the simulation
and game independent of the authoring tools and of any model service.

Create the files privately under the selected working directory. Publish the
complete directory with Darwin's exclusive rename so a failed edit or a
competing writer cannot overwrite another project. Keep generated source
hashes separate from runtime evidence. A headless objective provides no
evidence of visible play, signing, installation or independent qualification.
