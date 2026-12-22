# ADR 0255 — Recover from missing SwiftPM resource bundles

## Decision

For #147, resolve AegisMetal resources before entering shader source setup.
The generated SwiftPM module accessor traps if the entire bundle is absent.
A guard around a file lookup on that accessor runs too late.

Share the Foundation lookup as a package-only utility in AegisCore. Each
target supplies its own literal bundle name and a marker class from the
owning image. No game input selects a search path. Look first in the main
application's resources, then the owning image's resource directory, then
the main bundle directory for command-line use. For an XCTest plug-in,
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

Add `--demo .build/release/aegis-demo` from the same release directory
to repeat the check for the street and rig fixtures in AegisAssets and
the streamed sectors and house in AegisDemo. Preserve on-demand loading.
The earlier checks run before the later bundles are installed. Limit copies
to 128 MiB of file contents and each route invocation to 90 seconds.
The replay CLI returns the structured reason `missingResources` before
creating a recording. After restoration require six matching headless
and 26 matching offscreen checkpoints across record and replay processes.
Both modes must report zero presented frames.

This tests whole-bundle absence. It does not validate individual resource
contents, support hot installation, cover independently packaged consumer
bundles or qualify a signed application for distribution.
