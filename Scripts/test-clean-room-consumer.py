#!/usr/bin/env python3
"""Check that the clean-room example uses an exact remote AEGIS pin and public product."""

import json
import re
import argparse
import os
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
CONSUMER = ROOT / "Examples" / "CleanRoomGame"
ENGINE_URL = "https://github.com/mehul0810/aegis-engine.git"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


def parsed_dependencies(disable_sandbox: bool) -> list[dict]:
    command = ["swift", "package"]
    if disable_sandbox:
        command.append("--disable-sandbox")
    command.extend(["--package-path", str(CONSUMER), "dump-package"])
    if disable_sandbox:
        # A confined local agent shell may deny writes to the user's default Clang cache.
        with tempfile.TemporaryDirectory(prefix="aegis-clean-room-module-cache-", dir="/private/tmp") as cache:
            environment = os.environ.copy()
            environment["CLANG_MODULE_CACHE_PATH"] = cache
            result = subprocess.run(command, check=False, capture_output=True, text=True, env=environment)
    else:
        result = subprocess.run(command, check=False, capture_output=True, text=True)
    if result.returncode != 0:
        raise SystemExit(f"SwiftPM could not parse the clean-room manifest:\n{result.stderr.strip()}")
    try:
        return json.loads(result.stdout)["dependencies"]
    except (json.JSONDecodeError, KeyError, TypeError) as error:
        raise SystemExit(f"SwiftPM returned an invalid parsed manifest: {error}") from error


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--disable-swiftpm-sandbox",
        action="store_true",
        help="Disable SwiftPM's manifest subprocess sandbox for constrained local environments.",
    )
    args = parser.parse_args()

    manifest = (CONSUMER / "Package.swift").read_text(encoding="utf-8")
    root_manifest = (ROOT / "Package.swift").read_text(encoding="utf-8")
    source = (CONSUMER / "Sources" / "CleanRoomGame" / "main.swift").read_text(encoding="utf-8")
    resolved = json.loads((CONSUMER / "Package.resolved").read_text(encoding="utf-8"))
    capabilities = json.loads((ROOT / "CAPABILITIES.json").read_text(encoding="utf-8"))

    revisions = re.findall(r'revision:\s*"([0-9a-f]{40})"', manifest)
    require(len(revisions) == 1, "Clean-room package must contain one exact 40-character AEGIS revision pin.")
    require(ENGINE_URL in manifest, "Clean-room package must use the repository's canonical GitHub URL.")
    require(".package(path:" not in manifest and ".package(path: " not in manifest,
            "Local path dependencies are not valid clean-room consumer evidence.")
    require('.product(name: "AegisCore", package: "aegis-engine")' in manifest,
            "Clean-room package must import the public AegisCore product.")
    require(re.search(r'\.library\(name:\s*"AegisCore"', root_manifest) is not None,
            "Root SwiftPM manifest no longer exposes the AegisCore product.")
    require("import AegisCore" in source and "goalReached" in source,
            "Consumer route must use AegisCore and report a checked game outcome.")

    pins = [pin for pin in resolved.get("pins", [])
            if pin.get("identity") == "aegis-engine" and pin.get("location") == ENGINE_URL]
    require(len(pins) == 1, "Package.resolved must contain exactly one AEGIS remote pin.")
    require(pins[0].get("state", {}).get("revision") == revisions[0],
            "Package.resolved revision does not match the manifest's exact AEGIS pin.")

    dependencies = parsed_dependencies(args.disable_swiftpm_sandbox)
    require(len(dependencies) == 1, "Parsed clean-room manifest must have exactly one dependency.")
    dependency = dependencies[0]
    source_control = dependency.get("sourceControl", [])
    require(len(source_control) == 1 and "fileSystem" not in dependency,
            "Parsed clean-room manifest must use one remote source-control dependency and no local paths.")
    source = source_control[0]
    remote_locations = source.get("location", {}).get("remote", [])
    require(len(remote_locations) == 1 and remote_locations[0].get("urlString") == ENGINE_URL,
            "Parsed source-control dependency does not use the canonical AEGIS GitHub URL.")
    requirement = source.get("requirement", {})
    require(requirement == {"revision": [revisions[0]]},
            "Parsed AEGIS dependency must use the exact revision pin, not a range, branch, or tag.")
    require(source.get("identity") == "aegis-engine",
            "Parsed AEGIS dependency identity changed unexpectedly.")

    entries = {entry["id"]: entry for entry in capabilities["capabilities"]}
    external = entries.get("external_game_consumer")
    require(external is not None, "CAPABILITIES.json does not describe external_game_consumer.")
    require("Examples/CleanRoomGame/Package.swift" in external.get("evidence", []),
            "The external-game capability must link to this consumer fixture.")
    print(f"Clean-room consumer pin verified: {revisions[0]}")
    print(f"Capability registry: {external['summary']}")


if __name__ == "__main__":
    main()
