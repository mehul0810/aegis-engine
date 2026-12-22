# ADR 0255 — Recover from a missing Metal resource bundle

## Decision

For #147, resolve AegisMetal resources before entering shader source setup.
The generated SwiftPM module accessor traps if the entire bundle is absent.
A guard around a file lookup on that accessor runs too late.

Use one fallible lookup in AegisMetal. Look for
`AegisEngine_AegisMetal.bundle` in the main application's resources, the
resource directory of the image containing the renderer, then the main bundle
directory for command-line use. For a renderer linked into an XCTest plug-in,
also check beside that plug-in for the classic SwiftPM layout. Other hosts
never search a parent directory. Debug builds also honor absolute SwiftPM
resource overrides first. Release builds ignore both override variables.
Avoid searches relative to the working directory or a compiled-in path to the
developer's build tree. Report the missing bundle by name without a local path.

Keep the [snapshot artifact contract](0132-snapshot-metal-library-artifact.md).
An explicitly supplied verified artifact can still be used without engine
source. Never compile a consumer's decoy source as a fallback.

## Verification and limits

After a release build, run
`python3 Scripts/test-metal-bundle-recovery.py .build/release/aegis-benchmark`
on a Metal device. Add `--metalfx` on a device supporting temporal MetalFX on
macOS 14.4 or later. The test relocates a copy of the executable. It first
places the matching bundle in the working directory with both debug overrides
pointing there. Require exit 1 and a path-free resource error from snapshot
and exposure setup, plus the optional mixed-motion check. Move the bundle
beside the same executable and require successful checks in fresh processes.

This tests whole-bundle absence. It does not validate the contents of
individual shaders, repair other targets' missing resources, support hot
installation, or qualify a signed application for distribution.
