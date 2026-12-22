"""Exercise missing and restored SwiftPM resources in fresh release processes."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1 << 20), b""):
            checksum.update(block)
    return checksum.hexdigest()


def recovered(option, output, marker):
    if option == "--rig-clip-check":
        angles = json.loads(output)
        return len(angles) == 4 and all(abs(a - b) < 0.001 for a, b in zip(angles, (0, 0.65, -0.975, 0)))
    if option == "--streamed-sector-route-check":
        route = json.loads(output)
        return (len(route) == 2 and all(
            point["sector"] == sector and point["complete"] is complete and point["residentSectors"] == 2
            and abs(point["distanceMeters"] - distance) < 0.001
            for point, (sector, complete, distance) in zip(route, [(2, True, 18), (0, False, 1)])))
    return marker in output


def verify_sources(executable, bundle, working, env, metalfx):
    # Only edit disposable, ordinary copies. Keep the matching bytes beside
    # each test file for restoration and the valid-target symlink control.
    cases = [("PostProcessing/ToneMap.metal", "--exposure-meter-check", '"meterAndResolveMedianMS"'),
             ("Geometry/Street.metal", "--scene-snapshot-check", "Timing is synthetic and serial"),
             ("Geometry/Street.metal", "--ibl-probe-check", "HDR probe reference passed")]
    if metalfx:
        cases.append(("Geometry/StreetMotion.metal", "--mixed-metalfx-reference",
                      "Mixed MetalFX input and reset controls passed."))
    for relative, option, marker in cases:
        path = bundle / "Contents/Resources" / relative
        if path.resolve(strict=True) != bundle.parent.resolve() / path.relative_to(bundle.parent) or not path.is_file():
            raise RuntimeError("Expected a regular, unlinked resource copy")
        original = path.with_suffix(".original")
        path.rename(original)
        try:
            for fault in ("changed", "same-size", "link", "fifo", "oversize"):
                if fault == "changed":
                    path.write_bytes(original.read_bytes() + b"\n// stale revision")
                elif fault == "same-size":
                    data = original.read_bytes()
                    if b" " not in data:
                        raise RuntimeError("Expected a space for the equal-length edit")
                    path.write_bytes(data.replace(b" ", b"\t", 1))
                elif fault == "link":
                    path.symlink_to(original)
                elif fault == "fifo":
                    os.mkfifo(path)
                else:
                    path.write_bytes(b" " * 262_145)
                result = subprocess.run([executable, option], cwd=working, env=env, timeout=60,
                                        text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                message = "Missing or invalid Metal shader source. Restore the matching Metal resources."
                if (result.returncode != 1 or marker in result.stdout or str(working.parent) in result.stdout
                        or result.stdout.splitlines()[-1:] != [f"AEGIS benchmark failed: {message}"]):
                    raise RuntimeError(f"{relative} {fault} failed rejection check (exit {result.returncode})")
                path.unlink()
        finally:
            original.replace(path)
        result = subprocess.run([executable, option], cwd=working, env=env, timeout=60,
                                text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if result.returncode != 0 or marker not in result.stdout:
            raise RuntimeError(f"{relative} did not recover")
        print(option, relative, "rejected changed, same-size, linked, FIFO and oversized copies, then recovered")


def verify(binary, root, metalfx, demo):
    install = root / "install"
    working = root / "working"
    install.mkdir()
    working.mkdir()
    if demo and demo.parent != binary.parent:
        raise ValueError("Use executables from the same release directory")
    executables = [binary, demo] if demo else [binary]
    copies = {}
    remaining = 128 << 20

    def copy(source, target):
        nonlocal remaining
        remaining -= Path(source).stat().st_size
        if remaining < 0:
            raise ValueError("Release fixture exceeds 128 MiB")
        return shutil.copy2(source, target)

    for source in executables:
        target = install / source.name
        copy(source, target)
        copies[target] = digest(target)

    env = dict(os.environ, PACKAGE_RESOURCE_BUNDLE_PATH=str(working),
               PACKAGE_RESOURCE_BUNDLE_URL=str(working), AEGIS_BUILD_REVISION="resource-check",
               AEGIS_WEATHER_EVIDENCE_DIR=str(working))

    def replay(restored, mode, checkpoints, *flags):
        destination = working / f"{mode}.json"

        def run(option, code):
            result = subprocess.run([install / demo.name, option, destination, *flags], cwd=working, env=env,
                                    timeout=30, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if result.returncode != code or str(root) in result.stdout:
                raise RuntimeError(f"{option} restored={restored} unexpected result (exit {result.returncode})")
            report = json.loads(result.stdout)
            if restored and (report["mode"] != mode or report["presentedFrames"] != 0):
                raise RuntimeError(f"Expected {mode} replay without presentation")
            return report

        if not restored:
            failure = run("--replay-record", 1)
            if failure != {"schemaVersion": 1, "status": "error", "reason": "missingResources"} or destination.exists():
                raise RuntimeError("Missing replay fixtures must fail before publication")
        else:
            if run("--replay-record", 0)["status"] != "recorded":
                raise RuntimeError("Could not record after restoring replay fixtures")
            result = run("--replay-check", 0)
            if (result["status"] != "matched" or result["comparison"]["actualCount"] != checkpoints
                    or result["comparison"]["expectedCount"] != checkpoints):
                raise RuntimeError("Restored replay checkpoints did not match")
        print(mode, f"{checkpoints} checkpoints matched" if restored else "missing fixtures rejected without output")

    def probe(owner, cases):
        # A good copy in the working directory must not mask a broken install,
        # even with both debug overrides pointing at that directory.
        name = f"AegisEngine_Aegis{owner}.bundle"
        shutil.copytree(binary.parent / name, working / name, symlinks=True, copy_function=copy)
        recovery = "Metal resources" if owner == "Metal" else "resources"
        error = f"Missing or invalid {name}. Restore the matching {recovery}."
        for restored in (False, True):
            if restored:
                (working / name).rename(install / name)
            for source, option, marker in cases:
                executable = install / source.name
                result = subprocess.run([executable, option], cwd=working, env=env, timeout=90,
                                        text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                if restored:
                    passed = result.returncode == 0 and error not in result.stdout and recovered(option, result.stdout, marker)
                else:
                    label = "demo" if source == demo else "benchmark"
                    failure = f"AEGIS {label} failed: {error}"
                    passed = (result.returncode == 1 and result.stdout.splitlines()[-1:] == [failure]
                              and (marker is None or marker not in result.stdout) and str(root) not in result.stdout
                              and "Fatal error" not in result.stdout)
                if not passed:
                    raise RuntimeError(f"{option} restored={restored} unexpected result (exit {result.returncode})")
                print(option, "restored" if restored else "missing", "exit", result.returncode)
            if owner == "Demo":
                replay(restored, "headless", 6)
                replay(restored, "offscreen", 26, "--offscreen")

    metal = [(binary, "--scene-snapshot-check", "Timing is synthetic and serial"),
             (binary, "--exposure-meter-check", '"meterAndResolveMedianMS"')]
    if metalfx:
        metal.append((binary, "--mixed-metalfx-reference", "Mixed MetalFX input and reset controls passed."))
    probe("Metal", metal)
    verify_sources(install / binary.name, install / "AegisEngine_AegisMetal.bundle", working, env, metalfx)
    if demo:
        probe("Assets", [(binary, "--pbr-neutral-check", '"neutralMedianMS"'),
                         (demo, "--rig-clip-check", None)])
        probe("Demo", [(demo, "--streamed-sector-route-check", None),
                       (demo, "--residential-check", "Home route passed")])

    for executable, expected in copies.items():
        if digest(executable) != expected:
            raise RuntimeError("The relocated executable changed during verification")
        print("Verified", executable.name, "SHA-256", expected)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("benchmark", type=Path)
    parser.add_argument("--metalfx", action="store_true", help="also require temporal MetalFX on macOS 14.4+")
    parser.add_argument("--demo", type=Path, help="also exercise the asset and native demo bundles")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aegis-resources-") as directory:
        verify(options.benchmark.resolve(strict=True), Path(directory), options.metalfx,
               options.demo.resolve(strict=True) if options.demo else None)
