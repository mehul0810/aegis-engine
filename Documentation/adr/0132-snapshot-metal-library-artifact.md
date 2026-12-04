# ADR 0132: Offline Metal library for generic scene snapshots

**Status.** Proposed packaging contract for issue #32. The standalone builder and probe exercise the shader used by `SceneSnapshotRenderer` at base `2cdcd8c67bb85409ca438e5fcab95becafdf4c3c`. The renderer still compiles source during construction when it has mesh inputs.

## Build and artifact identity

Run `python3 Scripts/snapshot-metallib.py build <new-directory>` with an installed Xcode Metal compiler. The parent directory must exist. The builder copies the exact reviewed bytes of `Shaders/Geometry/Street.metal` to a fresh build directory, gives the compiler fixed relative paths and a fresh module cache, then publishes the completed directory in one rename. An unsuccessful compile can be retried with the same destination. The existing all-shader AIR compilation check serves a separate CI purpose.

The single-source Metal driver compiles and links with `-target air64-apple-macos14.0 -std=metal3.1`. This selects a GPU intermediate representation and deployment floor for a future arm64 macOS consumer. Pin the Xcode build, SDK build and Metal compiler version in the release build environment. A toolchain change requires two clean builds and a new reviewed library digest before updating the package pin.

The proposed package uses two fixed resources.

| File | Contract |
| --- | --- |
| `SceneSnapshot.metallib` | One library built from the pinned source. The output limit is 8 MiB. The builder reports its SHA-256 for independent pinning. |
| `SceneSnapshot.json` | Canonical UTF-8 JSON with sorted keys, two-space indentation and a trailing newline, limited to 4 KiB. Schema 1 records shader ABI 2, target, MSL version, source digest, filename, byte count, library digest and required entry points by stage. |

The build pins the entire shader source conservatively. Review every source-digest change. Bump the shader ABI for incompatible changes to entry points, buffer indices, layout/stride, resource types or stage interfaces. Review host-only changes under the same rule, including the camera and instance records in `SceneSnapshotSubmissionPlan.swift` and encoded bindings in `SceneSnapshotRenderer.swift`. A symbol/stage check cannot establish buffer-layout compatibility.

A future release loader should obtain the expected ABI and reviewed library digest from the consuming build, independently of the sidecar. Require the matching artifact before pipeline creation, load it on the selected device, and report missing resources, incompatible ABI/digest or a Metal load error. Source compilation belongs behind explicit development configuration. Keep the current empty-mesh path free of shader work. Pipeline reuse, package resource lookup and these renderer behaviors await integration.

## Reproduce the isolated checks

Run these checks from the checkout root on a Mac with the Metal toolchain installed.

```sh
work=$(mktemp -d)
python3 Scripts/test-snapshot-metallib.py
python3 Scripts/snapshot-metallib.py build "$work/library"
# ABI 2 pin from the 2026-12-04 Apple M1 Max reproduction below.
pin=f41a3995a8fd8241d98111f059bafb5c19725fc56be6c9e1ef0635612927e8f3
python3 Scripts/snapshot-metallib.py verify "$work/library" --expected-sha256 "$pin"
xcrun --sdk macosx swiftc -j 2 -target arm64-apple-macos14.0 \
  -module-cache-path "$work/swift-cache" Scripts/probe-snapshot-metallib.swift -o "$work/probe"
python3 Scripts/snapshot-metallib.py verify "$work/library" --expected-sha256 "$pin" \
  --device-probe "$work/probe"
```

The offline verifier requires Python only and uses fixed filenames. The optional probe is a headless test executable. It opens the library by URL on the selected Metal device, resolves the two vertex and seven fragment entry points used by the generic renderer, and checks their stages. Device absence fails a requested probe.

| 2026-12-03 observation | Result |
| --- | --- |
| Build host | arm64 macOS 27.0.1 (26A434), Xcode 27.0 (27A266a), macOS SDK 27.0 (26A425), Apple metal 32023.921 |
| Tool availability | `xcrun --sdk macosx metal` compiled and linked directly. Lookup for a separate `metallib` executable failed. |
| Rebuild tolerance | Zero byte differences for both files across two relocated builds with fresh caches. Library size 837,976 bytes. The earlier ABI 1 library pin was `63d74ac37f4b663a6a008d1c0fc5b32398f367ae6795ee9cb012fc22dd75c56b`. |
| Device access | The sandbox reported no Metal device. With host device access, Apple M1 Max opened the library and resolved all nine required functions with matching stages. |
| Negative controls | The CLI suite rejects missing, oversized and malformed resources, incompatible manifest fields, a changed library with a rewritten digest, and unreviewed shader source. Missing tools leave no partial output. |

The 2026-12-03 table records the earlier ABI 1 build. The sampler-bearing scene-snapshot entry points selected after issue #58 require ABI 2; the historical ABI 1 digest is not a valid pin for the current builder.

| 2026-12-04 ABI 2 reproduction | Result |
| --- | --- |
| Build host | arm64 macOS 27.0.1 (26A434), Xcode 27.0 (27A266a), macOS SDK 27.0 (26A425), Apple metal 32023.921 (metalfe-32023.921.6). |
| Artifact | Schema 1, shader ABI 2, 878,760 bytes, library SHA-256 `f41a3995a8fd8241d98111f059bafb5c19725fc56be6c9e1ef0635612927e8f3`; source SHA-256 `d17857f935441a2e5c1015d58d41ddd83b9571de50e1f355fc61f1c123839d5a`. |
| Rebuild and device probe | The six CLI checks passed with identical bytes across relocated builds. The optional probe loaded all nine selected functions on Apple M1 Max. |

## Next acceptance gate

Integrate the resource pair into a staged arm64 release consumer with the renderer's actual bundle lookup and host bindings. Exercise a valid package and disposable copies with missing or incompatible resources on a machine without developer tools, including macOS 14 before declaring support at the deployment floor. Loading these symbols on one host establishes neither pipeline compatibility nor hardware qualification.

Use the existing two-view synthetic snapshot workload and its geometry/color checks. On the same device, OS, formats, scene, poses and dimensions, require exact visible pixel bytes for the deterministic SDR source and packaged paths. Compare active pixels across both views, excluding row padding. Report the first differing coordinate/channel and the maximum channel delta on failure. Do not relax the gate based on the first failing run. HDR and other device/OS combinations require their own results.

Measure fresh-process startup and repeated renderer construction separately. Alternate source and packaged runs with the same meshes, material variants and pipeline configuration. Record sample counts, milliseconds at p50/p95, run-to-run spread, OS/device/toolchain and cache conditions. A fresh process may reuse a driver cache. Keep file loading, library creation, pipeline creation and first completed frame distinguishable where possible. Timing is observational until repeated paired runs establish noise and a defensible threshold. This checkpoint includes no frame comparison or startup timing.
