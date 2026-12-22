"""Exercise missing and restored SwiftPM Metal resources in fresh release processes."""

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


BUNDLE = "AegisEngine_AegisMetal.bundle"
FAILURE = f"AEGIS benchmark failed: Missing or invalid {BUNDLE}. Restore the matching Metal resources."


def verify(binary, root, metalfx):
    # The good copy starts in the working directory. A release binary must
    # ignore both this decoy and SwiftPM's debug-only bundle overrides.
    install = root / "install"
    working = root / "working"
    install.mkdir()
    working.mkdir()
    executable = install / "aegis-benchmark"
    shutil.copy2(binary, executable)
    digest = hashlib.sha256(executable.read_bytes()).digest()
    shutil.copytree(binary.parent / BUNDLE, working / BUNDLE, symlinks=True)
    env = dict(os.environ, PACKAGE_RESOURCE_BUNDLE_PATH=str(working),
               PACKAGE_RESOURCE_BUNDLE_URL=str(working), AEGIS_BUILD_REVISION="resource-check")
    probes = {"--scene-snapshot-check": "Timing is synthetic and serial",
              "--exposure-meter-check": '"meterAndResolveMedianMS"'}
    if metalfx:
        probes["--mixed-metalfx-reference"] = "Mixed MetalFX input and reset controls passed."

    for restored in (False, True):
        if restored:
            (working / BUNDLE).rename(install / BUNDLE)
        for option, marker in probes.items():
            result = subprocess.run([executable, option], cwd=working, env=env, timeout=60,
                                    text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if restored:
                passed = result.returncode == 0 and marker in result.stdout and FAILURE not in result.stdout
            else:
                passed = (result.returncode == 1 and result.stdout.splitlines()[-1:] == [FAILURE]
                          and marker not in result.stdout and str(root) not in result.stdout
                          and "Fatal error" not in result.stdout)
            if not passed:
                raise RuntimeError(f"{option} restored={restored} unexpected result (exit {result.returncode})")
            print(option, "restored" if restored else "missing", "exit", result.returncode)
    if hashlib.sha256(executable.read_bytes()).digest() != digest:
        raise RuntimeError("The relocated benchmark changed during verification")
    print("Verified executable SHA-256", digest.hex())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("benchmark", type=Path)
    parser.add_argument("--metalfx", action="store_true", help="also require temporal MetalFX on macOS 14.4+")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aegis-resources-") as directory:
        verify(options.benchmark.resolve(strict=True), Path(directory), options.metalfx)
