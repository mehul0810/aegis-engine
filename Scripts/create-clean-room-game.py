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

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Samples/PinnedScene/Scripts"))
from phase_runner import PhaseError, PhaseOutputLimit, PhaseTimeout, run_phase


EXAMPLES = Path(__file__).resolve().parents[1] / "Examples"
CONSUMER = EXAMPLES / "CleanRoomGame"
TEMPLATE = CONSUMER / "Recipe"
SCENE = EXAMPLES / "SceneDocumentConsumer"
SOURCES = Path("Sources/CleanRoomGame")
ORIGIN = 1_000_000_000_000
REGIONAL_SOURCES = ("Play.swift", "ResumeState.swift", "LiveSave.swift", "LiveTools.swift",
                    "FootTools.swift", "Streetscape.swift", "Actors.swift", "CourierMotion.swift",
                    "CourierArms.swift", "CourierFigure.swift")
# The reviewed lock also binds Package.swift through SwiftPM's originHash.
# Refresh only with a reviewed recipe update and a real resolved build.
RECIPE_LOCK_SHA256 = "e10369959d80708c30ea233e323aebca41bb7f329d42b0a041de03457bc237d1"
REGIONAL_LOCK_SHA256 = "f71b4d0010549c8e5b857cbcd565c757d74cfa8070ff4b0edb747996829060ca"
ENGINE_REVISION = re.compile(r"[a-f0-9]{40}", re.ASCII)
JOLT_REVISION = "31563d34c249147beadee0eb61994dc3b65b57bf"
VEHICLE = SOURCES / "vehicle.mesh"
VEHICLE_BYTES = 768 * 1024


def recipe(raw):
    def unique(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError("recipe.duplicate_key")
        return fields

    if len(os.fsencode(raw)) > 512:
        raise ValueError("recipe.over_512_bytes")
    spec = json.loads(raw, object_pairs_hook=unique)
    version = spec.get("schemaVersion") if isinstance(spec, dict) else None
    keys = {"schemaVersion", "goalZMeters"}
    if type(version) is int and version == 2:
        if "vehicleSHA256" in spec:
            digest = spec["vehicleSHA256"]
            if not isinstance(digest, str) or not re.fullmatch("[a-f0-9]{64}", digest):
                raise ValueError("recipe.vehicleSHA256_expected_lowercase_hex")
            keys.add("vehicleSHA256")
        if spec.keys() != keys | {"handoffZMeters"}:
            raise ValueError("recipe.expected_schemaVersion_2_goalZMeters_and_handoffZMeters")
    elif type(version) is not int or version != 1 or spec.keys() != keys:
        raise ValueError("recipe.expected_schemaVersion_1_and_goalZMeters")
    if version == 2 and (type(spec["handoffZMeters"]) is not int or not -5 <= spec["handoffZMeters"] <= -1):
        raise ValueError("recipe.handoffZMeters_must_be_integer_minus5_to_minus1")
    if type(spec["goalZMeters"]) is not int or not -22 <= spec["goalZMeters"] <= -9:
        raise ValueError("recipe.goalZMeters_must_be_integer_minus22_to_minus9")
    return spec


def json_bytes(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def read_file(path, maximum=16384, *, directory=None, single_link=False):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or ((directory is not None or single_link) and info.st_nlink != 1):
            raise ValueError("template.expected_regular_file" if directory is None
                             else "verification.unreadable_or_unsafe_entry")
        data = source.read(maximum + 1)
    if not 0 < len(data) <= maximum:
        raise ValueError("template.invalid_file_size" if directory is None else "verification.changed_file")
    return data


def checked_pins(root, *, regional=False, expected_engine_revision=None):
    return checked_pin_bytes(read_file(root / "Package.swift"), read_file(root / "Package.resolved"),
                             regional=regional, expected_engine_revision=expected_engine_revision)


def checked_pin_bytes(manifest, raw, *, regional=False, expected_engine_revision=None):
    if expected_engine_revision is not None and ENGINE_REVISION.fullmatch(expected_engine_revision) is None:
        raise ValueError("engine_revision.expected_full_lowercase_sha")
    if expected_engine_revision is None and hashlib.sha256(raw).hexdigest() != (
            REGIONAL_LOCK_SHA256 if regional else RECIPE_LOCK_SHA256):
        raise ValueError("template.unreviewed_lock")
    try:
        lock = json.loads(raw)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise ValueError("template.invalid_resolved_pins") from error
    try:
        if set(lock) != {"originHash", "pins", "version"} or lock["version"] != 3:
            raise ValueError
        if not isinstance(lock["pins"], list) or len(lock["pins"]) != 2:
            raise ValueError
        pins = {}
        locations = {
            "aegis-engine": "https://github.com/mehul0810/aegis-engine.git",
            "joltphysics": "https://github.com/untoldengine/JoltPhysics.git",
        }
        for pin in lock["pins"]:
            if (set(pin) != {"identity", "kind", "location", "state"}
                    or pin["kind"] != "remoteSourceControl"
                    or pin["location"] != locations.get(pin["identity"])
                    or set(pin["state"]) != {"revision"}
                    or pin["identity"] in pins):
                raise ValueError
            pins[pin["identity"]] = pin["state"]["revision"]
        if (set(pins) == {"aegis-engine", "joltphysics"}
                and pins["joltphysics"] == JOLT_REVISION
                and all(isinstance(sha, str) and ENGINE_REVISION.fullmatch(sha) for sha in pins.values())
                and lock["originHash"] == hashlib.sha256(manifest).hexdigest()
                and manifest.count(f'revision: "{pins["aegis-engine"]}"'.encode()) == 1
                and (expected_engine_revision is None
                     or pins["aegis-engine"] == expected_engine_revision)):
            return pins
    except (KeyError, TypeError, ValueError):
        pass
    raise ValueError("template.invalid_resolved_pins")


def configure_package(root, revision, *, regional, vehicle):
    # Validate the checked-in template before creating a derived lockfile.
    pins = checked_pins(root, regional=regional)
    if revision is None and not vehicle:
        return pins
    if revision is None:
        revision = pins["aegis-engine"]
    if ENGINE_REVISION.fullmatch(revision) is None:
        raise ValueError("engine_revision.expected_full_lowercase_sha")
    manifest_path = root / "Package.swift"
    manifest = read_file(manifest_path)
    updated, count = re.subn(rb'(revision: ")[a-f0-9]{40}(")',
                             lambda match: match.group(1) + revision.encode("ascii") + match.group(2),
                             manifest)
    if count != 1:
        raise ValueError("template.expected_single_engine_pin")
    if vehicle:
        anchor = b'.copy("handoff.txt")]'
        if updated.count(anchor) != 1:
            raise ValueError("template.expected_regional_resources")
        updated = updated.replace(anchor, b'.copy("handoff.txt"), .copy("vehicle.mesh")],\n'
                                          b'            swiftSettings: [.define("AUTHORED_VEHICLE")]')
    lock_path = root / "Package.resolved"
    lock = json.loads(read_file(lock_path))
    for pin in lock["pins"]:
        if pin["identity"] == "aegis-engine":
            pin["state"]["revision"] = revision
            break
    else:
        raise ValueError("template.invalid_resolved_pins")
    lock["originHash"] = hashlib.sha256(updated).hexdigest()
    manifest_path.write_bytes(updated)
    lock_path.write_bytes((json.dumps(lock, indent=2) + "\n").encode("utf-8"))
    return checked_pins(root, regional=regional, expected_engine_revision=revision)


def stage_vehicle(root, digest, cli, base):
    # Use one fixed leaf and a single read. Validate the exact bytes that ship.
    try:
        data = read_file(VEHICLE.name, VEHICLE_BYTES, single_link=True)
    except (OSError, ValueError):
        raise ValueError("vehicle.expected_single_regular_file_1_to_786432_bytes") from None
    actual = hashlib.sha256(data).hexdigest()
    if actual != digest:
        raise ValueError("vehicle.sha256_mismatch")
    (root / VEHICLE).write_bytes(data)
    scene = json.loads(base)
    scene["instances"][0].update(meshIdentifier=10, positionMeters=[ORIGIN, 0, ORIGIN - 6])
    scene_path = root / "vehicle-scene.json"
    scene_path.write_bytes(json_bytes(scene))
    try:
        raw = run_phase("vehicle validation", [cli, "validate", scene_path, "--assets", root / "assets.json",
                        "--format", "json"], timeout=5, capture_stdout=True, max_stdout_bytes=4096,
                        stdin_target=subprocess.DEVNULL, stderr_target=subprocess.DEVNULL, quiet=True)
        report = json.loads(raw)
        assets = report["assets"]
        if not (report["status"] == "valid" and report["command"] == "validate"
                and isinstance(assets, list) and len(assets) == 1
                and type(assets[0]["identifier"]) is int and assets[0]["identifier"] == 10
                and type(report["sourceByteCount"]) is int and report["sourceByteCount"] == len(data)
                and type(report["logicalByteCount"]) is int and 0 < report["logicalByteCount"] <= 2 * 1024 * 1024):
            raise ValueError
    except (PhaseError, ValueError, KeyError, TypeError, RecursionError):
        raise ValueError("vehicle.invalid_pack_or_logical_budget") from None
    # The only substitution is the locally computed fixed-width hexadecimal hash.
    loader = read_file(TEMPLATE / "Regional/Vehicle.swift.in")
    if loader.count(b"@VEHICLE_SHA256@") != 1:
        raise ValueError("template.expected_vehicle_digest")
    (root / SOURCES / "Vehicle.swift").write_bytes(loader.replace(b"@VEHICLE_SHA256@", actual.encode("ascii")))


def project_limit(relative):
    return VEHICLE_BYTES if relative == VEHICLE else 16384


def publish(staged, name):
    # Darwin's renamex_np with RENAME_EXCL publishes the complete directory only
    # if the leaf is still absent, including when a second writer races us.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    if rename(os.fsencode(staged), os.fsencode(name), 0x00000004):
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number))


def verify_project(name, staged):
    """Compare the pristine tree without following links or running any project code."""
    def compare(parent, leaf, expected):
        fd = os.open(leaf, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        try:
            # Only the trusted, newly generated tree determines the walk and its depth.
            remaining = {p.name: p for p in expected.iterdir()}
            with os.scandir(fd) as entries:
                for entry in entries:
                    source = remaining.pop(entry.name, None)
                    if source is None:
                        raise ValueError("verification.unexpected_entry")
                    if source.is_dir():
                        compare(fd, entry.name, source)
                    else:
                        limit = project_limit(source.relative_to(staged))
                        if read_file(entry.name, limit, directory=fd) != read_file(source, limit):
                            raise ValueError("verification.changed_file")
            if remaining:
                raise ValueError("verification.missing_entry")
        finally:
            os.close(fd)

    try:
        compare(None, name, staged)
    except OSError:
        raise ValueError("verification.unreadable_or_unsafe_entry") from None


def audit_provenance(name, expected_sha256):
    """Read-only, no tool invocation: verify a pristine tree against an externally retained receipt hash."""
    if not re.fullmatch(r"[A-Za-z][A-Za-z0-9_-]{0,47}", name):
        raise ValueError("destination.expected_simple_leaf_name")
    if not re.fullmatch(r"[a-f0-9]{64}", expected_sha256):
        raise ValueError("provenance.expected_sha256")

    def unique(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError("provenance.duplicate_key")
        return fields

    def read_tree(directory, entries, prefix=""):
        # Open all intermediates by descriptor; O_NOFOLLOW on a nested
        # leaf alone would otherwise follow an attacker-selected parent.
        remaining = set(entries)
        with os.scandir(directory) as listing:
            for entry in listing:
                if entry.name not in remaining:
                    raise ValueError("provenance.unexpected_entry")
                remaining.remove(entry.name)
                expected = entries[entry.name]
                key = prefix + entry.name
                if isinstance(expected, dict):
                    fd = os.open(entry.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
                                 | os.O_NONBLOCK, dir_fd=directory)
                    try:
                        read_tree(fd, expected, key + "/")
                    finally:
                        os.close(fd)
                elif hashlib.sha256(read_file(entry.name, directory=directory)).hexdigest() != expected:
                    raise ValueError("provenance.changed_file")
        if remaining:
            raise ValueError("provenance.missing_entry")

    fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        raw = read_file("provenance.json", directory=fd)
        if hashlib.sha256(raw).hexdigest() != expected_sha256:
            raise ValueError("provenance.anchor_mismatch")
        receipt = json.loads(raw, object_pairs_hook=unique)
        if (not isinstance(receipt, dict) or set(receipt) != {"schemaVersion", "scope", "pins", "filesSHA256"}
                or type(receipt["schemaVersion"]) is not int or receipt["schemaVersion"] != 1
                or receipt["scope"] not in ("engine_owned_headless_drive", "engine_owned_regional_drive")):
            raise ValueError("provenance.invalid_receipt")
        regional = receipt["scope"] == "engine_owned_regional_drive"
        leaves = ("mesh-9.json", "scene.json", "Game.swift", "RouteGoal.swift")
        if regional:
            leaves += REGIONAL_SOURCES + ("handoff.txt",)
        root_leaves = ("assets.json", "drive.json", "Package.swift", "Package.resolved")
        files = receipt["filesSHA256"]
        expected_paths = set(root_leaves) | {f"{SOURCES}/{leaf}" for leaf in leaves}
        if (not isinstance(files, dict) or set(files) != expected_paths
                or not all(isinstance(v, str) and re.fullmatch(r"[a-f0-9]{64}", v) for v in files.values())):
            raise ValueError("provenance.invalid_file_set")
        tree = {leaf: files[leaf] for leaf in root_leaves}
        tree["provenance.json"] = expected_sha256
        tree["Sources"] = {"CleanRoomGame": {leaf: files[f"{SOURCES}/{leaf}"] for leaf in leaves}}
        read_tree(fd, tree)
        manifest = read_file("Package.swift", directory=fd)
        lock = read_file("Package.resolved", directory=fd)
        spec_raw = read_file("drive.json", 512, directory=fd)
        for leaf, content in (("Package.swift", manifest), ("Package.resolved", lock), ("drive.json", spec_raw)):
            if hashlib.sha256(content).hexdigest() != files[leaf]:
                raise ValueError("provenance.changed_file")
        pins = checked_pin_bytes(manifest, lock, regional=regional)
        if pins != receipt["pins"] or recipe(spec_raw.decode("utf-8"))["schemaVersion"] != (2 if regional else 1):
            raise ValueError("provenance.invalid_recipe_or_pins")
        return {"schemaVersion": 1, "scope": receipt["scope"], "pins": pins,
                "provenanceSHA256": expected_sha256, "verifiedFileCount": len(files),
                "evidence": "pristine_source_bytes_only"}
    finally:
        os.close(fd)


def create(name, spec, cli, *, verify=False, package_output=None, with_previews=False,
           engine_revision=None):
    if engine_revision is not None and ENGINE_REVISION.fullmatch(engine_revision) is None:
        raise ValueError("engine_revision.expected_full_lowercase_sha")
    if with_previews and (package_output is None or spec["schemaVersion"] != 2):
        raise ValueError("previews.require_regional_package")
    if sys.platform != "darwin":
        raise ValueError("host.requires_macos")
    if not re.fullmatch(r"[A-Za-z][A-Za-z0-9_-]{0,47}", name):
        raise ValueError("destination.expected_simple_leaf_name")
    if package_output is not None and not re.fullmatch(r"[A-Za-z][A-Za-z0-9_-]{0,47}", package_output):
        raise ValueError("destination.expected_simple_leaf_name")
    if not verify and os.path.lexists(package_output if package_output is not None else name):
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
        vehicle = "vehicleSHA256" in spec
        if vehicle:
            manifest["assets"].append({"meshIdentifier": 10, "path": str(VEHICLE)})
        (root / "assets.json").write_bytes(json_bytes(manifest))
        (root / "drive.json").write_bytes(json_bytes(spec))
        (sources / "mesh-9.json").write_bytes(read_file(SCENE / "mesh-9.json", 4096))
        base = read_file(SCENE / "scene-v1.json", 4096)
        if vehicle:
            stage_vehicle(root, spec["vehicleSHA256"], cli, base)
        (parent / "base.json").write_bytes(base)
        position = [ORIGIN, 0, ORIGIN + spec["goalZMeters"]]
        # edit-v1 validates the catalog and both the source and resulting snapshot.
        with (parent / "edit.json").open("wb") as output:
            try:
                run_phase("scene edit", [cli, "edit-v1", parent / "base.json", "--assets", root / "assets.json",
                          "--set", "3", "7", "9", *map(str, position)], timeout=5, stdout_target=output,
                          max_stdout_bytes=4096, stdin_target=subprocess.DEVNULL,
                          stderr_target=subprocess.DEVNULL, quiet=True)
            except PhaseOutputLimit:
                raise ValueError("scene.edit_v1_output_too_large") from None
            except PhaseTimeout:
                raise ValueError("scene.edit_v1_timeout") from None
            except PhaseError:
                raise ValueError("scene.edit_v1_failed_check_cli_and_fixtures") from None
        edited = read_file(parent / "edit.json", 4096)
        expected = json.loads(base)
        expected["instances"][0]["positionMeters"] = position
        if json.loads(edited) != expected:
            raise ValueError("scene.unexpected_edit")
        (sources / "scene.json").write_bytes(edited)
        regional = spec["schemaVersion"] == 2
        template = TEMPLATE / "Regional" if regional else TEMPLATE
        game = template / "RegionalDrive.swift" if regional else CONSUMER / SOURCES / "main.swift"
        (sources / "Game.swift").write_bytes(read_file(game))
        if regional:
            for leaf in REGIONAL_SOURCES:
                (sources / leaf).write_bytes(read_file(template / leaf))
            # Only this bounded integer crosses the configuration boundary.
            (sources / "handoff.txt").write_bytes(str(spec["handoffZMeters"]).encode("ascii"))
        (sources / "RouteGoal.swift").write_bytes(read_file(TEMPLATE / "RouteGoal.swift"))
        for leaf in ("Package.swift", "Package.resolved"):
            (root / leaf).write_bytes(read_file(template / (leaf + ".in")))
        pins = configure_package(root, engine_revision, regional=regional, vehicle=vehicle)
        hashes = {}
        for file in root.rglob("*"):
            if file.is_file():
                relative = file.relative_to(root)
                hashes[str(relative)] = hashlib.sha256(read_file(file, project_limit(relative))).hexdigest()
        receipt = {"schemaVersion": 1, "scope": "engine_owned_regional_drive" if regional else "engine_owned_headless_drive",
                   "pins": pins, "filesSHA256": hashes}
        (root / "provenance.json").write_bytes(json_bytes(receipt))
        if verify or package_output is not None:
            verify_project(name, root)
            if package_output is not None:
                from clean_room_package import package
                output = parent / "output"
                report = package(root, output, spec, receipt, with_previews=with_previews)
                (output / "receipt.json").write_bytes(json_bytes(report))
                publish(output, package_output)
                return report
        else:
            publish(root, name)
        return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", help="New project name in this directory, e.g. Drive")
    parser.add_argument("--recipe", help='JSON, e.g. {"schemaVersion":1,"goalZMeters":-20} '
                        'or {"schemaVersion":2,"goalZMeters":-20,"handoffZMeters":-4} for save/resume. '
                        'Optional v2 vehicleSHA256 binds vehicle.mesh in the current directory.')
    parser.add_argument("--scene-cli", type=Path, help="Trusted built aegis-scene executable")
    parser.add_argument(
        "--engine-revision",
        help="Pin to a full lowercase AEGIS commit SHA; remote reachability is not checked",
    )
    parser.add_argument("--with-previews", action="store_true",
                        help="For --package with recipe 2, check Metal playback and export four offscreen PNGs.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--package", metavar="OUTPUT", help="Verify a pristine project, build a fresh copy "
                      "and test a local ad-hoc signed app in a new output directory.")
    mode.add_argument("--audit-provenance", metavar="EXPECTED_SHA256",
                      help="Read-only verify a pristine tree using an independently retained receipt hash.")
    mode.add_argument("--verify", action="store_true",
                        help="Compare an unbuilt project with fresh generation. Do not publish or execute it.")
    args = parser.parse_args()
    try:
        if args.audit_provenance is not None:
            if args.recipe is not None or args.scene_cli is not None or args.with_previews or args.engine_revision is not None:
                raise ValueError("provenance.audit_requires_no_generation_inputs")
            result = audit_provenance(args.destination, args.audit_provenance)
        else:
            if args.recipe is None or args.scene_cli is None:
                raise ValueError("generation.requires_recipe_and_scene_cli")
            result = create(args.destination, recipe(args.recipe), args.scene_cli.resolve(),
                            verify=args.verify, package_output=args.package, with_previews=args.with_previews,
                            engine_revision=args.engine_revision)
    except FileExistsError:
        code = "destination.exists_choose_an_unused_name"
    except subprocess.TimeoutExpired:
        code = "scene.edit_v1_timeout"
    except (UnicodeDecodeError, json.JSONDecodeError):
        code = "invalid_json_check_recipe_and_fixtures"
    except ValueError as error:
        code = str(error)
    except OSError as error:
        code = f"filesystem.error_{error.errno}"
    else:
        status = ("audited" if args.audit_provenance is not None else "packaged" if args.package
                  else "verified" if args.verify else "created")
        print(json_bytes({"status": status, **result}).decode(), end="")
        return
    print(json.dumps({"status": "failed", "code": code}))
    sys.exit(1)


if __name__ == "__main__":
    main()
