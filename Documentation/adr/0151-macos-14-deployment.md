# ADR 0151: Restore the macOS 14 deployment target

## Context

Raising the root package minimum to macOS 26 prevented SwiftPM from building
a macOS 14 consumer even when it used only the default renderer. The
[Metal 4 rollout](https://github.com/mehul0810/aegis-engine/issues/123)
and [packaging qualification](https://github.com/mehul0810/aegis-engine/issues/28)
are still open. A deployment minimum is separate from the SDK used to compile
newer APIs.

## Decision

Target macOS 14 in the engine, the two pinned examples, the disposable
candidate consumer and the signed sample plist. Preserve both remote pins.
Keep Metal 4 opt-in and check runtime availability in both spatial pass tests.
Build with a Metal 4 capable SDK. The default renderer stays unchanged.

Restore the [ABI 3 offline artifact](0132-snapshot-metal-library-artifact.md)
target and its independently verified macOS 14 digest together. The loader
continues to reject mismatched manifests. Consumers that packaged the previous
macOS 26 artifact should rebuild it. Until then, bundled-with-fallback mode
uses the existing source fallback.

The relocated sample check stages all declared SwiftPM source and test targets.
After signature verification it checks both the packaged minimum and the
executable's Mach-O minimum before running the headless checks.

## Evidence and limits

On an M1 Max running macOS 27.0.1, two clean builds of the macOS 14 library
produced identical 900,108-byte outputs and matched the recorded ABI 3 digest.
The device resolved all nine required functions. All three engine executables
reported a Mach-O minimum of 14.0. The sample's signed plist and binary also
reported 14.0. This checks the build and packaging contract on a newer host.
Running the same artifacts on macOS 14 remains a separate qualification step.
