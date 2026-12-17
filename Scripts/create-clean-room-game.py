#!/usr/bin/env python3
"""Generate a pinned, headless driving game in a new child of the current directory."""

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile


EXAMPLES = Path(__file__).resolve().parents[1] / "Examples"
CONSUMER = EXAMPLES / "CleanRoomGame"
TEMPLATE = CONSUMER / "Recipe"
SCENE = EXAMPLES / "SceneDocumentConsumer"
SOURCES = Path("Sources/CleanRoomGame")
ORIGIN = 1_000_000_000_000


def recipe(raw):
    def unique(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError("recipe.duplicate_key")
        return fields

    if len(os.fsencode(raw)) > 512:
        raise ValueError("recipe.over_512_bytes")
    spec = json.loads(raw, object_pairs_hook=unique)
    if (not isinstance(spec, dict) or spec.keys() != {"schemaVersion", "goalZMeters"}
            or type(spec["schemaVersion"]) is not int or spec["schemaVersion"] != 1):
        raise ValueError("recipe.expected_schemaVersion_1_and_goalZMeters")
    if type(spec["goalZMeters"]) is not int or not -22 <= spec["goalZMeters"] <= -9:
        raise ValueError("recipe.goalZMeters_must_be_integer_minus22_to_minus9")
    return spec


def json_bytes(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def read_file(path, maximum=16384):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as source:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("template.expected_regular_file")
        data = source.read(maximum + 1)
    if not 0 < len(data) <= maximum:
        raise ValueError("template.invalid_file_size")
    return data


def checked_pins(root):
    manifest = read_file(root / "Package.swift")
    lock = json.loads(read_file(root / "Package.resolved"))
    try:
        pins = {pin["identity"]: pin["state"]["revision"] for pin in lock["pins"]}
        if (lock["version"] == 3 and lock["originHash"] == hashlib.sha256(manifest).hexdigest()
                and len(lock["pins"]) == 2 and set(pins) == {"aegis-engine", "joltphysics"}
                and all(isinstance(sha, str) and re.fullmatch(r"[a-f0-9]{40}", sha) for sha in pins.values())
                and f'revision: "{pins["aegis-engine"]}"'.encode() in manifest):
            return pins
    except (KeyError, TypeError):
        pass
    raise ValueError("template.invalid_resolved_pins")


def publish(staged, name):
    # Darwin's renamex_np with RENAME_EXCL publishes the complete directory only
    # if the leaf is still absent, including when a second writer races us.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    if rename(os.fsencode(staged), os.fsencode(name), 0x00000004):
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number))


def create(name, spec, cli):
    if sys.platform != "darwin":
        raise ValueError("host.requires_macos")
    if not re.fullmatch(r"[A-Za-z][A-Za-z0-9_-]{0,47}", name):
        raise ValueError("destination.expected_simple_leaf_name")
    if os.path.lexists(name):
        raise FileExistsError
    if not cli.is_file() or not os.access(cli, os.X_OK):
        raise ValueError("tool.expected_aegis_scene_executable")

    with tempfile.TemporaryDirectory(dir=".") as temporary:
        parent = Path(temporary)
        root = parent / "game"
        sources = root / SOURCES
        sources.mkdir(parents=True)
        manifest = {"schemaVersion": 1, "assets": [
            {"meshIdentifier": 9, "path": str(SOURCES / "mesh-9.json")}
        ]}
        (root / "assets.json").write_bytes(json_bytes(manifest))
        (root / "drive.json").write_bytes(json_bytes(spec))
        (sources / "mesh-9.json").write_bytes(read_file(SCENE / "mesh-9.json", 4096))
        base = read_file(SCENE / "scene-v1.json", 4096)
        (parent / "base.json").write_bytes(base)
        position = [ORIGIN, 0, ORIGIN + spec["goalZMeters"]]
        # edit-v1 validates the catalog and both the source and resulting snapshot.
        with (parent / "edit.json").open("wb") as output:
            edit = subprocess.run(
                [cli, "edit-v1", parent / "base.json", "--assets", root / "assets.json",
                 "--set", "3", "7", "9", *map(str, position)],
                stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.DEVNULL, timeout=5,
            )
        if edit.returncode:
            raise ValueError("scene.edit_v1_failed_check_cli_and_fixtures")
        edited = read_file(parent / "edit.json", 4096)
        expected = json.loads(base)
        expected["instances"][0]["positionMeters"] = position
        if json.loads(edited) != expected:
            raise ValueError("scene.unexpected_edit")
        (sources / "scene.json").write_bytes(edited)
        (sources / "Game.swift").write_bytes(read_file(CONSUMER / SOURCES / "main.swift"))
        (sources / "RouteGoal.swift").write_bytes(read_file(TEMPLATE / "RouteGoal.swift"))
        for leaf in ("Package.swift", "Package.resolved"):
            (root / leaf).write_bytes(read_file(TEMPLATE / (leaf + ".in")))
        pins = checked_pins(root)
        hashes = {str(file.relative_to(root)): hashlib.sha256(read_file(file)).hexdigest()
                  for file in root.rglob("*") if file.is_file()}
        receipt = {"schemaVersion": 1, "scope": "engine_owned_headless_drive",
                   "pins": pins, "filesSHA256": hashes}
        (root / "provenance.json").write_bytes(json_bytes(receipt))
        publish(root, name)
        return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", help="New project name in this directory, e.g. Drive")
    parser.add_argument("--recipe", required=True, help='JSON, e.g. {"schemaVersion":1,"goalZMeters":-20}')
    parser.add_argument("--scene-cli", type=Path, required=True, help="Trusted built aegis-scene executable")
    args = parser.parse_args()
    try:
        result = create(args.destination, recipe(args.recipe), args.scene_cli.resolve())
    except FileExistsError:
        code = "destination.exists_choose_an_unused_name"
    except subprocess.TimeoutExpired:
        code = "scene.edit_v1_timeout"
    except json.JSONDecodeError:
        code = "invalid_json_check_recipe_and_fixtures"
    except ValueError as error:
        code = str(error)
    except OSError as error:
        code = f"filesystem.error_{error.errno}"
    else:
        print(json_bytes({"status": "created", **result}).decode(), end="")
        return
    print(json.dumps({"status": "failed", "code": code}))
    sys.exit(1)


if __name__ == "__main__":
    main()
