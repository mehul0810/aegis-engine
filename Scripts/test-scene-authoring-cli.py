#!/usr/bin/env python3
"""Exercise the headless scene authoring command through its public CLI."""

import copy
from hashlib import sha256
import json
import subprocess
import time
import resource
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCENE_FIXTURE = ROOT / "Examples" / "SceneDocumentConsumer" / "scene-v1.json"
MESH_FIXTURE = ROOT / "Examples" / "SceneDocumentConsumer" / "mesh-9.json"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


def run(command: Path, *arguments: object) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [str(command), *(str(argument) for argument in arguments)],
        check=False,
        capture_output=True,
        text=True,
        timeout=30,
    )


def write_json(path: Path, value: object) -> None:
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")


def check_composition(command, directory, fixture, scene, manifest):
    template = copy.deepcopy(fixture)
    for view in template["views"]:
        view["camera"]["positionMeters"] = view["worldOriginMeters"] = [0, 0, 0]
    child, parent = template["instances"]
    child["positionMeters"] = [2, 0, 0]
    parent["positionMeters"] = [0, 0, -4]
    source = directory / "local.json"
    write_json(source, template)
    original = scene.read_bytes(), source.read_bytes(), manifest.read_bytes()
    prefix = ["compose-v1", source, "--into", scene, "--assets", manifest, "--seed", 42]
    hierarchy = ["--parent", 3, 4]
    origin = 10**12

    def placement(index):
        return ["--copy", index, 0 if index == 2 else 100, origin, 0, origin, 0, 0, 0, 1, 1]

    override = ["--mesh", 3, 12, "--pose", 4, 0, 3, -4, 0, 1, 0, 0, 1]
    ids = [*range(1, 64), 2**32 - 1]
    copies = [placement(i) + (override if i == 2 else []) for i in ids]
    start = time.perf_counter()
    result = run(command, *prefix, *hierarchy, *sum(copies, []))
    elapsed = time.perf_counter() - start
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    print(f"scene compose {elapsed*1000:.2f} ms, cumulative child RSS upper bound {peak} bytes on macOS")
    if "--measure" in sys.argv:
        require(sys.platform == "darwin" and elapsed <= 2 and 0 < peak <= 128 * 1024**2,
                "Reference Mac composition budget exceeded")
    require(result.returncode == 0, result.stderr)
    combined = json.loads(result.stdout)
    rows = combined["instances"]
    require(combined["views"] == fixture["views"] and rows[:2] == fixture["instances"]
            and len(rows) == 130, "Destination was changed or lost")
    require([row["identifier"] for row in rows[2:]] == [(i << 32) | node for i in ids for node in (4, 3)]
            and [row["entityIdentifier"] for row in rows[2:]] == [(i << 32) | node for i in ids for node in (8, 7)]
            and all(row["visibilityMask"] == 2**64-1 for row in rows), "Identity or mask changed")
    require(rows[5]["positionMeters"] == [origin-2, 3, origin-4] and rows[5]["meshIdentifier"] == 12
            and rows[3]["meshIdentifier"] == 9 and rows[3]["positionMeters"][1] == 0,
            "Parent rotation, override or copy isolation failed")
    output = directory / "composed.json"
    output.write_text(result.stdout)
    valid = run(command, "validate", output, "--assets", manifest)
    require(valid.returncode == 0, valid.stdout + valid.stderr)
    for args in [
        [*hierarchy, "--parent", 4, 3, *placement(1)],
        [*hierarchy, *hierarchy, *placement(1)],
        [*placement(1), *placement(1)], [*placement(1), "--mesh", 3, 999],
        [*placement(1), "--mesh", 99, 12], [*placement(1), *override, *override],
        [*placement(1)[:-1], "nan"], [*placement(1)[:-1]], [*placement(1), "--pose", 3],
        [*placement(1)[:3], origin+200, *placement(1)[4:]],
        sum([placement(i) for i in range(1, 258)], []),
    ]:
        refused = run(command, *prefix, *args)
        require(refused.returncode == 2 and not refused.stdout and refused.stderr,
                f"Invalid composition accepted or partially published: {args[:12]}")
    output.write_text('{"instances":[],' + json.dumps(fixture)[1:])
    ambiguous = run(command, *prefix[:3], output, *prefix[4:], *placement(1))
    require(ambiguous.returncode == 2 and not ambiguous.stdout, "Conflicting instance lists accepted")
    output.write_text(r'{"instanc\u0065s":[],' + json.dumps(template)[1:])
    ambiguous_template = run(command, prefix[0], output, *prefix[2:], *placement(1))
    require(ambiguous_template.returncode == 2 and not ambiguous_template.stdout
            and "ambiguous" in ambiguous_template.stderr, "Escaped duplicate key accepted")
    long_seed = run(command, *prefix[:-1], "0"*65, *placement(1))
    require(long_seed.returncode == 2 and not long_seed.stdout, "Oversized seed accepted")
    output.write_text("{")
    for index, label in [(1, "Template"), (3, "Destination")]:
        malformed = prefix.copy()
        malformed[index] = output
        failure = run(command, *malformed, *placement(1))
        require(failure.returncode == 2 and not failure.stdout and label in failure.stderr
                and "scene." in failure.stderr, "Malformed input was not identified")
    conflict = copy.deepcopy(fixture)
    conflict["instances"][0]["entityIdentifier"] = (1 << 32) | 7
    write_json(output, conflict)
    collision = run(command, *prefix[:3], output, *prefix[4:], *placement(1))
    require(collision.returncode == 2 and not collision.stdout and "entity collides" in collision.stderr,
            "Destination entity collision accepted")
    replay = run(command, *prefix, *hierarchy, *sum(reversed(copies), []))
    require(replay.returncode == 0 and replay.stdout == result.stdout, "Composition recovery mismatch")
    require(original == (scene.read_bytes(), source.read_bytes(), manifest.read_bytes()), "Input modified")


def check_assembly(command, directory, fixture, scene, manifest):
    # Local coordinates and IDs are independent of the destination.
    origin = 10**12
    tower = copy.deepcopy(fixture)
    for view in tower["views"]:
        view["camera"]["positionMeters"] = view["worldOriginMeters"] = [0, 0, 0]
    tower["instances"][0].update(positionMeters=[1, 0, 0], entityIdentifier=8)
    tower["instances"][1]["positionMeters"] = [0, 0, -4]
    marker = copy.deepcopy(tower)
    marker["instances"] = [dict(tower["instances"][0], identifier=5, entityIdentifier=6,
                                positionMeters=[0.25, 0, 0])]
    a, b = directory / "tower.json", directory / "marker.json"
    write_json(a, tower)
    write_json(b, marker)
    inputs = (scene, manifest, a, b, directory / "mesh-9.json", directory / "mesh-12.json")
    before = [p.read_bytes() for p in inputs]
    print("assembly input SHA-256", [(p.name, sha256(content).hexdigest()) for p, content in zip(inputs, before)])
    prefix = ["assemble-v1", scene, "--assets", manifest, "--revision", 23]
    tower_args = ["--template", 31, 7, a, "--parent", 3, 4]
    marker_args = ["--template", 32, 9, b]
    templates = [*tower_args, *marker_args]
    identity = [0, 0, 0, 1, 1]
    root = ["--copy", 10, 31, origin-1, 1, origin, 0, 0, 1, 0, 2,
            "--pose", 3, 1, 0.5, 0, *identity]
    attached = ["--copy", 1, 32, 0.25, 0, 1, *identity, "--attach", 10, 3, "--mesh", 5, 12]
    lone = ["--copy", 11, 32, origin+2, -1, origin-4, *identity]
    copies = [*attached, *root, *lone]
    args = [*prefix, *templates, *copies]
    start = time.perf_counter()
    result = run(command, *args)
    elapsed = time.perf_counter() - start
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    require(result.returncode == 0 and "revision=23 copies=3 instances=4" in result.stderr, result.stderr)
    print(f"assembly {elapsed*1000:.2f} ms, cumulative child RSS upper bound {peak} bytes on macOS",
          result.stderr.strip())
    if "--measure" in sys.argv:
        require(sys.platform == "darwin" and elapsed <= 2 and 0 < peak <= 128 * 1024**2,
                "Reference Mac assembly budget exceeded")
    combined = json.loads(result.stdout)
    rows = combined["instances"][2:]
    require(combined["views"] == fixture["views"] and combined["instances"][:2] == fixture["instances"],
            "Assembly changed the destination")
    expected = [(10, 4, 8, 12), (10, 3, 8, 9), (11, 5, 6, 9), (1, 5, 6, 12)]
    require([(r["identifier"], r["entityIdentifier"], r["meshIdentifier"]) for r in rows]
            == [((i << 32) | n, (i << 32) | e, m) for i, n, e, m in expected], "Bad assembly identity")
    require([r["positionMeters"] for r in rows] == [[origin-1, 1, origin-8], [origin-3, 0, origin-8],
                                                    [origin+2.25, -1, origin-4], [origin-4, 0, origin-6]]
            and rows[-1]["scale"] == [2, 2, 2], "Attachment did not inherit the correct pose")
    moved_root = [*root[:3], origin+4, *root[4:]]
    moved = run(command, *prefix, *templates, *attached, *moved_root, *lone)
    require(moved.returncode == 0, moved.stderr)
    edited = json.loads(moved.stdout)["instances"][2:]
    require(edited[2] == rows[2] and edited[-1]["positionMeters"] == [origin+1, 0, origin-6]
            and edited[-1]["identifier"] == rows[-1]["identifier"], "Edited the wrong subtree")

    # Move only the attached copy. Moving the entire parent could hide a missing child.
    shifted = run(command, *prefix, *templates, *attached[:3], -0.75, *attached[4:], *root, *lone)
    require(shifted.returncode == 0, shifted.stderr)
    child_rows = json.loads(shifted.stdout)["instances"]
    require(child_rows[:-1] == combined["instances"][:-1]
            and child_rows[-1]["positionMeters"] == [origin-2, 0, origin-6], "Child edit escaped its branch")

    def reject(*bad, reason=""):
        failed = run(command, *bad)
        require(failed.returncode == 2 and not failed.stdout and failed.stderr and reason in failed.stderr,
                f"Expected no partial assembly ({reason}): {bad[:10]} {failed.stderr[:120]}")

    reject(*prefix[:-1], 0, *templates, *copies)
    reject(*prefix, *tower_args, *tower_args, *root)
    reject(*prefix, *sum([["--template", i, 1, b] for i in range(1, 66)], []), *lone, reason="64 distinct")
    reject(*prefix, *tower_args, "--template", 32, 0, b, *copies)
    reject(*prefix, *templates, *root)  # unused template
    reject(*prefix, *marker_args, *root, reason="unknownTemplate")
    reject(*prefix, *tower_args, "--parent", 4, 3, *root, reason="cycle")
    reject(*prefix, *templates, *root, *attached, *attached)
    reject(*prefix, *templates, *root, *lone, "--attach", 999, 4, reason="unknownParent")
    reject(*prefix, *templates, *root, *lone, "--attach", 10, 88, reason="unknownAnchor")
    reject(*prefix, *templates, *root[:11], "--attach", 1, 5, *attached, reason="cycle")
    reject(*prefix, *templates, *root, *attached, "--attach", 10, 4)
    reject(*prefix, *templates, *root, *lone, "--mesh", 99, 9, reason="invalidOverride")
    reject(*prefix, *templates, *root, *lone, "--mesh", 5, 404)
    reject(*prefix, *templates, *root, *lone[:-1], "nan")
    reject(*prefix, *templates, *root, *lone[:3], origin+200, *lone[4:])
    reject(*prefix, *templates, *root, *lone, "--pose", 5, 0, 0)
    chain = ["--copy", 1, 32, origin, 0, origin, *identity]
    for i in range(2, 66):
        chain.extend(["--copy", i, 32, 0, 0, 0, *identity, "--attach", i-1, 5])
    require(run(command, *prefix, *marker_args, *chain[:-14]).returncode == 0, "Depth 64 refused")
    reject(*prefix, *marker_args, *chain, reason="depthExceeded")
    unknown = directory / "bad-template.json"
    malformed = copy.deepcopy(marker)
    malformed["instances"][0]["meshIdentifier"] = 999
    write_json(unknown, malformed)
    reject(*prefix, "--template", 32, 9, unknown, *lone, "--mesh", 5, 9, reason="999")
    write_json(unknown, dict(marker, schemaVersion=2))
    reject(*prefix, "--template", 32, 9, unknown, *lone, reason="Template 32")
    unknown.write_text(r'{"instanc\u0065s":[],' + json.dumps(marker)[1:])
    reject(*prefix, "--template", 32, 9, unknown, *lone, reason="ambiguous")
    # Each file fits alone. Together they exceed one shared input limit by one byte.
    unknown.write_bytes(b.read_bytes().ljust(4*1024**2 - len(a.read_bytes()) + 1))
    reject(*prefix, *tower_args, "--template", 32, 9, unknown, *copies, reason="remaining")
    manifest_text = manifest.read_text()
    duplicate = manifest_text.replace('"path": "mesh-9.json"', r'"path": "mesh-9.json", "p\u0061th": "mesh-12.json"')
    require(duplicate != manifest_text, "Missing duplicate-key control")
    unknown.write_text(duplicate)
    reject(*prefix[:3], unknown, *prefix[4:], *templates, *copies, reason="ambiguous")
    unknown.write_text('{"assets":[],' + manifest_text[1:])
    reject(*prefix[:3], unknown, *prefix[4:], *templates, *copies, reason="ambiguous")
    for encoding in ("utf-16", "utf-32"):
        unknown.write_bytes(manifest_text.encode(encoding))
        reject(*prefix[:3], unknown, *prefix[4:], *templates, *copies, reason="UTF-8")
    unknown.write_bytes(b"\xef\xbb\xbf" + manifest_text.encode())
    require(run(command, "validate", scene, "--assets", unknown).returncode == 0, "UTF-8 BOM refused")
    filenames = directory / "nested"
    filenames.mkdir()
    name = "\u0301mesh.json"
    (filenames / name).write_bytes((directory / "mesh-9.json").read_bytes())
    mapped = json.loads(manifest_text)
    mapped["assets"][0]["path"] = "nested/" + name
    unknown.write_text(json.dumps(mapped, ensure_ascii=False), encoding="utf-8")
    require(run(command, "validate", scene, "--assets", unknown).returncode == 0, "Valid UTF-8 name refused")
    for bad_path in ("nested\\" + name, "nested/\x00mesh.json"):
        mapped["assets"][0]["path"] = bad_path
        write_json(unknown, mapped)
        validation = run(command, "validate", scene, "--assets", unknown, "--format", "json")
        require(validation.returncode == 1 and "manifest.invalid_asset_path" in validation.stdout,
                "Path preflight must validate filesystem separator bytes")

    collision = copy.deepcopy(fixture)
    collision["instances"][0]["entityIdentifier"] = (1 << 32) | 6
    write_json(unknown, collision)
    reject(prefix[0], unknown, *prefix[2:], *templates, *copies, reason="entity collides")
    replay = run(command, *prefix, *marker_args, *tower_args, *lone, *root, *attached)
    require(replay.returncode == 0 and replay.stdout == result.stdout and replay.stderr == result.stderr,
            "Canonical assembly changed after rollback and reordering")
    require(before == [p.read_bytes() for p in inputs], "Assembly modified a source")
    paths = []
    for name, output in (("before", result), ("moved", moved), ("child", shifted), ("recovered", replay)):
        path = directory / f"nested-{name}.json"
        path.write_text(output.stdout)
        paths.append(path)
    return paths


def check_preview(command, directory, fixture, manifest, changed, nested):
    # A non-aligned row width catches stride bugs. Use the shipped PNG decoder
    # to compare pixel data rather than relying on stable compression metadata.
    source = directory / "preview.json"
    candidate = copy.deepcopy(fixture)
    candidate["views"][1]["camera"]["positionMeters"][0] += 1
    write_json(source, candidate)

    def capture(path, view=1, width=336, height=189):
        return subprocess.run([command, "preview-v1", path, "--assets", manifest, "--view",
                               str(view), str(width), str(height)], capture_output=True, timeout=30)

    def save(name, path, view=1):
        result = capture(path, view)
        require(result.returncode == 0 and f"Offscreen view={view} size=336x189".encode() in result.stderr,
                f"Preview failed: {result.stderr!r}")
        (directory / name).write_bytes(result.stdout)

    save("original.png", source)
    save("alternate.png", source, 2)
    save("changed.png", changed)
    for rejected in [capture(source, 99), capture(source, width=337), capture(source, width=0),
                     capture(source, width=3840, height=2161), capture(source, width=2**63)]:
        require(rejected.returncode == 2 and not rejected.stdout and rejected.stderr, "Bad preview request accepted")
    mismatch = capture(source, width=114, height=64)
    require(mismatch.returncode == 2 and not mismatch.stdout and b"aspect ratio" in mismatch.stderr,
            "Small target missed renderer aspect rejection")
    invalid = directory / "invalid-preview.json"
    candidate["instances"][1]["meshIdentifier"] = 999
    write_json(invalid, candidate)
    failure = capture(invalid)
    require(failure.returncode == 2 and not failure.stdout and b"999" in failure.stderr,
            "Preview published despite invalid assets")
    save("recovered.png", source)
    names = ["original.png", "alternate.png", "changed.png", "recovered.png"]
    decoded = subprocess.run(["swift", ROOT / "Scripts/compare-route-png.swift", "--inspect",
                              "336", "189", directory, *names], capture_output=True, check=True, timeout=90)
    hashes = [frame["rgba"] for frame in json.loads(decoded.stdout)["frames"]]
    require(len(set(hashes[:3])) == 3 and hashes[0] == hashes[3], "Camera, edit or recovery pixels incorrect")
    # An asymmetric, red triangle begins at screen center and extends up and right.
    # This catches a flipped image or swapped channels even if replay is consistent.
    clear = directory / "clear"
    clear.mkdir()
    sample = copy.deepcopy(fixture)
    sample["instances"] = [sample["instances"][1]]
    sample["views"][0]["directionalLight"]["intensity"] = 1
    write_json(source, sample)
    save("triangle.png", source)
    sample["instances"] = []
    write_json(source, sample)
    save("clear/triangle.png", source)
    comparison = subprocess.run(["swift", ROOT / "Scripts/compare-route-png.swift", "--measure",
                                 "336", "189", clear, directory, "triangle.png"],
                                capture_output=True, check=True, timeout=90)
    frame = json.loads(comparison.stdout)["frames"][0]
    red, green, blue = frame["candidate"]["meanLinearRGB"]
    require(frame["reference"]["meanLuminance"] == 0 and red > green > blue
            and 167 <= frame["firstChange"]["x"] <= 169 and 35 <= frame["firstChange"]["row"] <= 39,
            f"Unexpected triangle framing or color: {frame}")
    # Use decoded RGB to establish a lower bound on changed pixels. A pixel
    # can contribute at most one to the unnormalized sum of mean RGB errors.
    original, moved, child, recovered = nested
    mesh_files = [directory / f"mesh-{index}.json" for index in (9, 12)]
    preview_assets = [sha256(path.read_bytes()).hexdigest() for path in mesh_files]
    print("assembly preview meshes 9, 12 SHA-256", *preview_assets)
    for name in ["hierarchy.png", "child.png", "recovery.png"]:
        save("clear/" + name, original)
    save("hierarchy.png", moved)
    save("child.png", child)
    save("recovery.png", recovered)
    comparison = subprocess.run(["swift", ROOT / "Scripts/compare-route-png.swift", "--quality",
                                 "336", "189", clear, directory, "hierarchy.png", "child.png", "recovery.png"],
                                capture_output=True, check=True, timeout=90)
    change, isolated, replay = json.loads(comparison.stdout)["frames"]
    bounds = [int(c["difference"]["rgbMAE"] * 336 * 189) for c in [change, isolated]]
    require(min(bounds) >= 16 and replay["matched"]
            and change["referenceRGBA"] == isolated["referenceRGBA"] == replay["candidateRGBA"],
            "Bad hierarchy preview or recovery")
    require(preview_assets == [sha256(path.read_bytes()).hexdigest() for path in mesh_files], "Preview changed a mesh")
    print(f"Parent and child edits changed at least {bounds} pixels and recovered {replay['candidateRGBA']}")
    print("Offscreen preview passed selected camera, edit, rejection, geometry, color and exact pixel recovery.")


def main() -> None:
    if len(sys.argv) < 2 or set(sys.argv[2:]) - {"--measure", "--with-metal"}:
        raise SystemExit("Usage: python3 Scripts/test-scene-authoring-cli.py <aegis-scene-executable> [--measure] [--with-metal]")
    command = Path(sys.argv[1]).resolve()
    require(command.is_file(), f"Scene authoring executable does not exist: {command}")

    base = json.loads(SCENE_FIXTURE.read_text(encoding="utf-8"))
    first_view = copy.deepcopy(base["views"][0])
    second_view = copy.deepcopy(first_view)
    second_view["identifier"] = 2
    first_instance = copy.deepcopy(base["instances"][0])
    first_instance["identifier"] = 3
    first_instance["entityIdentifier"] = 7
    second_instance = copy.deepcopy(first_instance)
    second_instance["identifier"] = 4
    second_instance["entityIdentifier"] = 8
    second_instance["meshIdentifier"] = 12
    fixture = {
        "schemaVersion": 1,
        "views": [first_view, second_view],
        "instances": [first_instance, second_instance],
    }

    with tempfile.TemporaryDirectory(prefix="aegis-scene-authoring-", dir="/private/tmp") as temporary:
        directory = Path(temporary)
        scene_path = directory / "scene.json"
        manifest_path = directory / "assets.json"
        mesh_9 = directory / "mesh-9.json"
        mesh_12 = directory / "mesh-12.json"
        write_json(scene_path, fixture)
        mesh_contents = MESH_FIXTURE.read_bytes()
        mesh_9.write_bytes(mesh_contents)
        mesh_12.write_bytes(mesh_contents)
        manifest = {
            "schemaVersion": 1,
            "assets": [
                {"meshIdentifier": 9, "path": "mesh-9.json"},
                {"meshIdentifier": 12, "path": "mesh-12.json"},
            ],
        }
        write_json(manifest_path, manifest)

        check_composition(command, directory, fixture, scene_path, manifest_path)
        nested = check_assembly(command, directory, fixture, scene_path, manifest_path)
        inspected = run(command, "inspect", scene_path)
        require(inspected.returncode == 0, f"Human inspect failed: {inspected.stderr.strip()}")
        require("2 views" in inspected.stdout and "2 instances" in inspected.stdout,
                f"Human inspect omitted the arbitrary scene counts: {inspected.stdout.strip()}")
        require("mesh=9" in inspected.stdout and "mesh=12" in inspected.stdout,
                f"Human inspect omitted distinct mesh references: {inspected.stdout.strip()}")

        invalid_view_fixture = copy.deepcopy(fixture)
        invalid_view_fixture["views"][1]["projection"]["farPlaneMeters"] = \
            invalid_view_fixture["views"][1]["projection"]["nearPlaneMeters"]
        write_json(scene_path, invalid_view_fixture)
        invalid_view = run(command, "inspect", scene_path, "--format", "json")
        require(invalid_view.returncode == 1, "An invalid view did not return a nonzero status.")
        invalid_view_report = json.loads(invalid_view.stdout)
        view_diagnostic = invalid_view_report["diagnostics"][0]
        require(view_diagnostic["code"] == "scene.invalid_view"
                and view_diagnostic["sourceField"] == "views[1].projection.farPlaneMeters"
                and view_diagnostic["viewIndex"] == 1
                and view_diagnostic["viewIdentifier"] == 2,
                f"Invalid-view diagnostic lost its record or field: {view_diagnostic}")

        malformed_field_fixture = copy.deepcopy(fixture)
        del malformed_field_fixture["instances"][1]["scale"]
        write_json(scene_path, malformed_field_fixture)
        malformed_field = run(command, "inspect", scene_path, "--format", "json")
        require(malformed_field.returncode == 1, "A missing scene field did not return a nonzero status.")
        malformed_field_diagnostic = json.loads(malformed_field.stdout)["diagnostics"][0]
        require(malformed_field_diagnostic["code"] == "scene.malformed"
                and malformed_field_diagnostic["sourceField"] == "instances[1].scale",
                f"Missing-field diagnostic did not name the missing field: {malformed_field_diagnostic}")

        invalid_instance_fixture = copy.deepcopy(fixture)
        invalid_instance_fixture["instances"][1]["scale"][0] = 0
        write_json(scene_path, invalid_instance_fixture)
        invalid_instance = run(command, "inspect", scene_path, "--format", "json")
        require(invalid_instance.returncode == 1, "An invalid instance did not return a nonzero status.")
        invalid_instance_diagnostic = json.loads(invalid_instance.stdout)["diagnostics"][0]
        require(invalid_instance_diagnostic["code"] == "scene.invalid_instance"
                and invalid_instance_diagnostic["sourceField"] == "instances[1].scale"
                and invalid_instance_diagnostic["instanceIndex"] == 1
                and invalid_instance_diagnostic["instanceIdentifier"] == 4,
                f"Invalid-instance diagnostic lost its record or field: {invalid_instance_diagnostic}")

        out_of_range_fixture = copy.deepcopy(fixture)
        out_of_range_fixture["instances"][0]["positionMeters"][0] += 101
        write_json(scene_path, out_of_range_fixture)
        out_of_range = run(command, "inspect", scene_path, "--format", "json")
        require(out_of_range.returncode == 1,
                "An instance outside a selected view's local offset budget succeeded.")
        out_of_range_diagnostic = json.loads(out_of_range.stdout)["diagnostics"][0]
        require(out_of_range_diagnostic["code"] == "scene.local_offset_exceeded"
                and out_of_range_diagnostic["sourceField"] == "instances[0].positionMeters"
                and out_of_range_diagnostic["viewIndex"] == 0
                and out_of_range_diagnostic["viewIdentifier"] == 1
                and out_of_range_diagnostic["instanceIndex"] == 0,
                f"Local-offset diagnostic lost its view or instance context: {out_of_range_diagnostic}")

        write_json(scene_path, fixture)
        machine_inspect = run(command, "inspect", scene_path, "--format", "json")
        require(machine_inspect.returncode == 0, "JSON inspect did not succeed.")
        inspect_report = json.loads(machine_inspect.stdout)
        require(inspect_report["status"] == "inspected"
                and inspect_report["viewCount"] == 2
                and inspect_report["instanceCount"] == 2
                and [view["identifier"] for view in inspect_report["views"]] == [1, 2]
                and [instance["meshIdentifier"] for instance in inspect_report["instances"]] == [9, 12],
                f"JSON inspect did not preserve view and instance IDs: {inspect_report}")

        valid = run(command, "validate", scene_path, "--assets", manifest_path, "--format", "json")
        require(valid.returncode == 0, f"Valid multi-view scene failed: {valid.stderr.strip()}")
        valid_report = json.loads(valid.stdout)
        require(valid_report["schemaVersion"] == 1 and valid_report["status"] == "valid"
                and valid_report["viewCount"] == 2 and valid_report["instanceCount"] == 2
                and [asset["identifier"] for asset in valid_report["assets"]] == [9, 12]
                and valid_report["sourceByteCount"] > 0
                and valid_report["logicalByteCount"] > 0
                and valid_report["diagnostics"] == [],
                f"Valid multi-view scene returned an unexpected report: {valid_report}")

        # Same geometry, different catalog material. Both instances will share it.
        variant = json.loads(mesh_contents)
        variant["linearColor"] = [0.8, 0.2, 0.1]
        colored = run(command, "color-v1", mesh_9, 0.8, 0.2, 0.1)
        require(colored.returncode == 0 and json.loads(colored.stdout) == variant, "Material edit failed")
        invalid_color = run(command, "color-v1", mesh_9, -1, 0, 1)
        require(invalid_color.returncode != 0 and not invalid_color.stdout, "Out of bounds color accepted")
        mesh_12.write_text(colored.stdout)
        original = scene_path.read_bytes()
        source_pack = mesh_12.read_bytes()
        edit = ["edit-v1", scene_path, "--assets", manifest_path]
        change = ["--set", 3, 17, 12, 1000000000001, 0, 999999999997]
        start = time.perf_counter()
        changed = run(command, *edit, *change)
        elapsed = time.perf_counter() - start
        peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
        print(f"scene edit {elapsed*1000:.2f} ms, cumulative child RSS upper bound {peak} bytes on macOS")
        if "--measure" in sys.argv:
            require(sys.platform == "darwin" and elapsed <= 2 and 0 < peak <= 128 * 1024**2,
                    "Reference Mac edit budget exceeded")
        require(changed.returncode == 0, changed.stderr)
        expected = copy.deepcopy(fixture)
        expected["instances"][0].update(entityIdentifier=17, meshIdentifier=12,
                                        positionMeters=[1000000000001, 0, 999999999997])
        require(json.loads(changed.stdout) == expected, "Unrelated scene state changed")
        saved = directory / "changed.json"
        saved.write_text(changed.stdout)
        loaded = run(command, "validate", saved, "--assets", manifest_path, "--format", "json")
        require(loaded.returncode == 0 and [a["identifier"] for a in json.loads(loaded.stdout)["assets"]] == [12],
                "Unused material pack was retained")
        undo = run(command, *edit, *change, "--undo")
        require(undo.returncode == 0 and undo.stdout.encode() == original, "Undo lost source bytes")
        for invalid in [["--undo"], change * 9, change + ["--set", 3, 17, 999, *change[-3:]],
                        ["--set", 99, *change[2:]], change[:-1] + ["nan"], change[:-1] + [0]]:
            rejected = run(command, *edit, *invalid)
            require(rejected.returncode != 0 and not rejected.stdout, "Invalid edit returned partial output")
        wrong_version = directory / "v2.json"
        write_json(wrong_version, dict(fixture, schemaVersion=2))
        require(run(command, "edit-v1", wrong_version, "--assets", manifest_path, *change).returncode != 0,
                "Unsupported edit version")
        require(run(command, *edit, *change).stdout == changed.stdout and scene_path.read_bytes() == original
                and mesh_12.read_bytes() == source_pack, "Nondeterministic recovery or input mutation")
        if "--with-metal" in sys.argv:
            check_preview(command, directory, fixture, manifest_path, saved, nested)
        mesh_12.write_bytes(mesh_contents)

        invalid_fixture = copy.deepcopy(fixture)
        invalid_fixture["instances"][1]["meshIdentifier"] = 99
        write_json(scene_path, invalid_fixture)
        invalid = run(command, "validate", scene_path, "--assets", manifest_path, "--format", "json")
        require(invalid.returncode == 1, "A missing mesh reference did not return a nonzero status.")
        invalid_report = json.loads(invalid.stdout)
        diagnostics = invalid_report["diagnostics"]
        require(invalid_report["status"] == "invalid" and len(diagnostics) == 1,
                f"Missing reference did not return one stable diagnostic: {invalid_report}")
        diagnostic = diagnostics[0]
        require(diagnostic["code"] == "asset.missing_reference"
                and diagnostic["sourceField"] == "instances[1].meshIdentifier"
                and diagnostic["instanceIndex"] == 1
                and diagnostic["instanceIdentifier"] == 4
                and diagnostic["assetIdentifier"] == 99
                and diagnostic["viewIdentifiers"] == [1, 2]
                and "mesh asset 99" in diagnostic["message"],
                f"Missing-reference diagnostic was not exact: {diagnostic}")

        human_invalid = run(command, "validate", scene_path, "--assets", manifest_path)
        require(human_invalid.returncode == 1,
                "Human validation did not return a nonzero status for a missing mesh reference.")
        for detail in (
            f"scene: {invalid_report['scene']}",
            "views: [1, 2]",
            "instance: index 1, identifier 4",
            "asset: 99",
            "sourceField: instances[1].meshIdentifier",
        ):
            require(detail in human_invalid.stdout,
                    f"Human diagnostic omitted {detail!r}: {human_invalid.stdout.strip()}")

        unsafe_manifest = copy.deepcopy(manifest)
        unsafe_manifest["assets"][0]["path"] = "../mesh-9.json"
        write_json(manifest_path, unsafe_manifest)
        traversal = run(command, "validate", scene_path, "--assets", manifest_path, "--format", "json")
        require(traversal.returncode == 1, "Parent traversal did not return a nonzero status.")
        traversal_report = json.loads(traversal.stdout)
        traversal_diagnostics = traversal_report["diagnostics"]
        require(len(traversal_diagnostics) == 1
                and traversal_diagnostics[0]["code"] == "manifest.invalid_asset_path"
                and traversal_diagnostics[0]["sourceField"] == "assets[0].path",
                f"Parent traversal did not receive an exact manifest diagnostic: {traversal_report}")

        with tempfile.TemporaryDirectory(prefix="aegis-scene-authoring-outside-", dir="/private/tmp") as outside:
            outside_directory = Path(outside)
            (outside_directory / "mesh-9.json").write_bytes(mesh_contents)
            (directory / "linked-assets").symlink_to(outside_directory, target_is_directory=True)
            symlink_manifest = copy.deepcopy(manifest)
            symlink_manifest["assets"][0]["path"] = "linked-assets/mesh-9.json"
            write_json(manifest_path, symlink_manifest)
            symlink_escape = run(command, "validate", scene_path, "--assets", manifest_path, "--format", "json")
            require(symlink_escape.returncode == 1,
                    "An asset symlink escaping the manifest directory did not return a nonzero status.")
            symlink_report = json.loads(symlink_escape.stdout)
            symlink_diagnostics = symlink_report["diagnostics"]
            require(len(symlink_diagnostics) == 1
                    and symlink_diagnostics[0]["code"] == "manifest.asset_path_escapes_root"
                    and symlink_diagnostics[0]["sourceField"] == "assets[0].path",
                    f"Symlink escape did not receive an exact manifest diagnostic: {symlink_report}")

    print("Headless scene authoring CLI passed: multi-view/multi-mesh inspection, source-located scene and asset diagnostics, human/JSON output, and symlink-safe manifest containment.")


if __name__ == "__main__":
    main()
