"""Build an original rig headlessly in Blender and verify its AEGIS export."""

import argparse
import base64
import json
from pathlib import Path
import re
import subprocess
import tempfile


FIXTURE = r"""
import bpy
import sys

bpy.ops.object.select_all(action="SELECT")
bpy.ops.object.delete(use_global=False)

armature = bpy.data.armatures.new("Rig")
rig = bpy.data.objects.new("Rig", armature)
bpy.context.collection.objects.link(rig)
bpy.context.view_layer.objects.active = rig
rig.select_set(True)
bpy.ops.object.mode_set(mode="EDIT")
root = armature.edit_bones.new("Root")
root.head, root.tail = (0, 0, 0), (0, 0, 0.6)
tip = armature.edit_bones.new("Tip")
tip.head, tip.tail = (0.2, 0, 0), (0.2, 0, 0.6)
tip.parent = root
bpy.ops.object.mode_set(mode="OBJECT")

mesh = bpy.data.meshes.new("Panel")
mesh.from_pydata([(-0.8, 0, -0.2), (0.8, 0, -0.2), (0.8, 0, 0.2), (-0.8, 0, 0.2)], [],
                 [(0, 1, 2), (0, 2, 3)])
mesh.update()
panel = bpy.data.objects.new("Panel", mesh)
bpy.context.collection.objects.link(panel)
material = bpy.data.materials.new("Copper")
material.diffuse_color = (0.8, 0.2, 0.05, 1)
material.metallic = 0.12
material.roughness = 0.65
mesh.materials.append(material)
panel.vertex_groups.new(name="Root").add([0, 3], 1, "REPLACE")
panel.vertex_groups.new(name="Tip").add([1, 2], 1, "REPLACE")
modifier = panel.modifiers.new("Linear rig", "ARMATURE")
modifier.object = rig
modifier.use_vertex_groups = True
modifier.use_bone_envelopes = False

joint = rig.pose.bones["Tip"]
joint.location.y = 0
joint.keyframe_insert(data_path="location", frame=1)
joint.location.y = 0.6
joint.keyframe_insert(data_path="location", frame=3)
bpy.context.scene.render.fps = 24
bpy.context.scene.frame_set(1)
bpy.ops.wm.save_as_mainfile(filepath=sys.argv[-1])
"""


SLEEVES = r"""
import bpy, math, sys
rig = bpy.data.objects["Rig"]
rig.animation_data_clear()
joint = rig.pose.bones["Tip"]
joint.location = (0, 0, 0)
joint.rotation_mode = "XYZ"
for frame, angle in enumerate([0, 0.55, -0.4, 0.3], 1):
    joint.rotation_euler.x = angle
    joint.keyframe_insert(data_path="rotation_euler", frame=frame)
bpy.context.scene.frame_set(1)

def sleeve(name, sides, thickness, defect="", split=False):
    width = sides + int(split)
    vertices, faces = [], []
    for ring in range(5):
        radius = 0.055 - 0.003 * ring + thickness
        for i in range(width):
            a = 2 * math.pi * (i % sides) / sides
            gap = (0.001 if defect == "open" else 0.0003) if i == sides and thickness else 0
            vertices.append((0.2 + radius * math.cos(a), radius * math.sin(a) - gap, 0.1 * (ring - 2)))
            if ring and i < sides:
                u = (ring - 1) * width + i
                v = (ring - 1) * width + (i + 1) % width
                faces.extend([(u, v, v + width), (u, v + width, u + width)])
    if defect == "topology":
        faces.reverse()
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(vertices, [], faces)
    mesh.update()
    if split and thickness:
        seam = mesh.attributes.new("aegis_seam", "INT", "EDGE")
        for edge in mesh.edges:
            u, v = sorted(edge.vertices)
            if v - u == width and u % width in (0, sides):
                pair = u // width + 1
                if defect == "missing" and u == 0:
                    continue
                if defect == "crossed" and u % width == sides and pair <= 2:
                    pair = 3 - pair
                seam.data[edge.index].value = pair
            if defect == "internal" and (u, v) == (1, 1 + width):
                seam.data[edge.index].value = 9
    mesh.materials.append(bpy.data.materials["Copper"])
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.collection.objects.link(obj)
    root, tip = (obj.vertex_groups.new(name=n) for n in ("Root", "Tip"))
    for i in range(len(vertices)):
        if defect == "weights" and i == 0:
            continue
        blend = 0 if defect == "motion" else min(1, max(0, (i // width - 1) / 2))
        if defect == "pull" and i == len(vertices) - 1:
            blend = 0.98
        root.add([i], 1 - blend, "REPLACE")
        tip.add([i], blend, "REPLACE")
    if defect != "binding":
        obj.modifiers.new("Linear rig", "ARMATURE").object = rig
    if defect == "moved":
        obj.keyframe_insert(data_path="location", frame=1)
        obj.location.x = 0.1
        obj.keyframe_insert(data_path="location", frame=2)

for sides in (8, 16):
    sleeve(f"Arm{sides}", sides, 0)
    sleeve(f"Inner{sides}", sides, 0.004)
    sleeve(f"Outer{sides}", sides, 0.010)
    sleeve(f"SplitArm{sides}", sides, 0, split=True)
    sleeve(f"SplitInner{sides}", sides, 0.004, split=True)
    sleeve(f"SplitOuter{sides}", sides, 0.010, split=True)
for defect in ("missing", "crossed", "internal", "open", "pull"):
    sleeve(defect, 8, 0.004, defect, split=True)
for defect in ("topology", "binding", "weights", "motion", "moved", "inside", "loose"):
    sleeve(defect, 8, {"inside": -0.002, "loose": 0.02}.get(defect, 0.004), defect)
bpy.ops.wm.save_as_mainfile(filepath=sys.argv[-1])
"""


PRESETS = r"""
import bpy, math, sys
for sides in (8, 16):
    for part in ("Arm", "Inner", "Outer"):
        obj = bpy.data.objects[f"Split{part}{sides}"]
        basis = obj.shape_key_add(name="Basis", from_mix=False)
        for name, delta in (("slim", -0.006), ("rounded", 0.004), ("broad", 0.012),
                            ("incompatible", 0.012 if part == "Arm" else -0.004)):
            key = obj.shape_key_add(name=name, from_mix=False)
            for i, point in enumerate(key.data):
                ring, column = divmod(i, sides + 1)
                angle = 2 * math.pi * (column % sides) / sides
                radius = delta * (1 - 0.15 * abs(ring - 2))
                point.co.x += radius * math.cos(angle)
                point.co.y += radius * math.sin(angle)
            key.value = 0.3
        if part == "Arm":
            for name in ("bodyOnly", "collapsed", "masked", "opened"):
                obj.shape_key_add(name=name, from_mix=False)
        else:
            broken = obj.shape_key_add(name="collapsed", from_mix=False)
            broken.data[1].co = basis.data[0].co
            obj.shape_key_add(name="masked", from_mix=False).vertex_group = "Tip"
            obj.shape_key_add(name="opened", from_mix=False).data[sides].co.y -= 0.002
bpy.ops.wm.save_as_mainfile(filepath=sys.argv[-1])
"""


def run(args, expected=0):
    result = subprocess.run(args, capture_output=True, text=True, timeout=60)
    if result.returncode != expected:
        raise SystemExit(f"Unexpected exit {result.returncode}: {result.stdout}{result.stderr}")
    return result


def rotate(vector, quaternion):
    def cross(a, b):
        return [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]

    xyz = quaternion[:3]
    w = quaternion[3]
    tangent = cross(xyz, vector)
    second = cross(xyz, tangent)
    return [vector[i] + 2 * (w * tangent[i] + second[i]) for i in range(3)]


def verify_fit(base, source, exporter, demo, directory):
    script = directory / "make-sleeves.py"
    script.write_text(SLEEVES, encoding="utf-8")
    sleeves = directory / "sleeves.blend"
    run([*base, source, "--python-exit-code", "1", "--python", script, "--", sleeves])

    def command(mesh, sides, path, last="4", low="1", split=False, project=sleeves):
        body = f"SplitArm{sides}" if split else f"Arm{sides}"
        return [*base, project, "--python-exit-code", "1", "--python", exporter, "--",
                "--mesh", mesh, "--armature", "Rig", "--skeleton-id", "77",
                "--first-frame", "1", "--last-frame", last, "--fit-body", body,
                "--min-clearance-mm", low, "--max-gap-mm", "15", "--output", path]

    for sides in (8, 16):
        for layer in ("Inner", "Outer"):
            name = f"{layer}{sides}"
            path = directory / f"{name}.json"
            log = run(command(name, sides, path)).stdout
            match = re.search(r"Fit samples=5 minClearanceMM=(\S+) maxGapMM=(\S+)", log)
            if not match or not 1 <= float(match[1]) <= float(match[2]) <= 15:
                raise SystemExit(f"Missing or invalid fit for {name}: {log}")
            print(name, match[0])
            run([demo, "--rig-pack-check", path])
            repeat = directory / f"{name}-repeat.json"
            run(command(name, sides, repeat))
            if path.read_bytes() != repeat.read_bytes():
                raise SystemExit(f"Unstable fit export for {name}")
    good = directory / "Inner8.json"
    before = good.read_bytes()
    path = directory / "rejected.json"
    for name, reason in [("topology", "matching indexed triangles"), ("binding", "armature modifier"),
                         ("weights", "positive deform weight"), ("motion", "frame 2"),
                         ("moved", "at frame 2"), ("inside", "at bind"), ("loose", "at bind")]:
        result = run(command(name, 8, path), expected=1)
        log = result.stdout + result.stderr
        if path.exists() or reason not in log or f"Garment '{name}'" not in log:
            raise SystemExit(f"Wrong failure for {name}: {log}")
    for args, reason, code in [({"last": "1300"}, "posed surface budget", 1), ({"low": "nan"}, "finite", 2)]:
        result = run(command("Outer16", 16, path, **args), expected=code)
        if path.exists() or reason not in result.stdout + result.stderr:
            raise SystemExit(f"Fit failed to enforce {reason}")
    run(command("motion", 8, good), expected=1)
    recovered = directory / "recovered.json"
    run(command("Inner8", 8, recovered))
    if before != good.read_bytes() or before != recovered.read_bytes():
        raise SystemExit("A failed fit changed the good pack or prevented recovery")

    seam = ["--max-seam-mm", "0.5"]
    for sides in (8, 16):
        for layer in ("Inner", "Outer"):
            name = f"Split{layer}{sides}"
            good = directory / f"{name}.json"
            log = run([*command(name, sides, good, split=True), *seam]).stdout
            match = re.search(r"Seam edgePairs=4 maxSeamMM=(\S+)", log)
            if not match or not 0.299 <= float(match[1]) <= 0.301:
                raise SystemExit(f"Unexpected seam measurement for {name}: {log}")
            print(name, match[0])
            run([demo, "--rig-pack-check", good])
            plain = directory / f"{name}-plain.json"
            run(command(name, sides, plain, split=True))
            if good.read_bytes() != plain.read_bytes():
                raise SystemExit(f"Seam check altered {name}")

    before = good.read_bytes()
    # Both openings are small enough to pass the paired body fit alone.
    for name in ("open", "pull"):
        run(command(name, 8, directory / f"{name}-control.json", split=True))
    for name, reason in [("missing", "requires two boundary edges"), ("crossed", "Inconsistent endpoint"),
                         ("internal", "non-boundary edge"), ("open", "open at bind"), ("pull", "open at frame 2")]:
        result = run([*command(name, 8, path, split=True), *seam], expected=1)
        log = result.stdout + result.stderr
        if path.exists() or reason not in log or f"Garment '{name}'" not in log:
            raise SystemExit(f"Wrong seam failure for {name}: {log}")
    for cmd, reason, code in [
        ([*command("Outer8", 8, path), *seam], "integer edge attribute", 1),
        ([*command("SplitOuter16", 16, path, last="1200", split=True), *seam], "budget with seams", 1),
        ([*command("SplitInner8", 8, path, split=True), "--max-seam-mm", "nan"], "finite nonnegative", 2),
    ]:
        result = run(cmd, expected=code)
        if path.exists() or reason not in result.stdout + result.stderr:
            raise SystemExit(f"Missing seam rejection: {reason}")
    run([*command("pull", 8, good, split=True), *seam], expected=1)
    recovered = directory / "seam-recovered.json"
    run([*command("SplitOuter16", 16, recovered, split=True), *seam])
    if before != good.read_bytes() or before != recovered.read_bytes():
        raise SystemExit("A failed seam check changed the good pack or prevented recovery")
    script = directory / "make-presets.py"
    script.write_text(PRESETS, encoding="utf-8")
    shaped = directory / "presets.blend"
    run([*base, sleeves, "--python-exit-code", "1", "--python", script, "--", shaped])
    verify_presets(directory, shaped, command, demo)


def verify_presets(directory, source, command, demo):
    def bake(mesh, sides, path, preset):
        args = command(mesh, sides, path, split=True, project=source)
        args.extend(["--max-seam-mm", "0.5"])
        if preset is not None:
            args.extend(["--shape-preset", preset])
        return args

    def vertices(pack):
        return json.loads(base64.b64decode(pack["mesh"]))["vertices"]

    for preset, offset in (("slim", -0.006), ("rounded", 0.004), ("broad", 0.012)):
        output = directory / preset
        output.mkdir()
        for sides in (8, 16):
            for layer, thickness in (("Inner", 0.004), ("Outer", 0.010)):
                name = f"Split{layer}{sides}"
                path = output / f"{name}.json"
                run(bake(name, sides, path, preset))
                run([demo, "--rig-pack-check", path])
                repeat = output / f"{name}-repeat.json"
                run(bake(name, sides, repeat, preset))
                if path.read_bytes() != repeat.read_bytes():
                    raise SystemExit(f"Unstable preset {preset} on {name}")
                pack, original = json.loads(path.read_bytes()), json.loads((directory / path.name).read_bytes())
                if any(pack[key] != original[key] for key in ("joints", "influences", "clip", "skeletonID")):
                    raise SystemExit(f"Changed bindings for {preset} on {name}")
                points = vertices(pack)
                if abs(points[2 * (sides + 1)][0] - (0.249 + thickness + offset)) > 1e-6:
                    raise SystemExit(f"Incorrect shape coordinates for {preset} on {name}")
                if points[0][3:6] == vertices(original)[0][3:6]:
                    raise SystemExit(f"Unchanged basis normals for {preset} on {name}")
        print(f"Verified {preset} at both resolutions and layers")

    good = directory / "slim" / "SplitInner8.json"
    before = good.read_bytes()
    rejected = directory / "bad-preset.json"
    # Stored basis coordinates can diverge from mesh.vertices in memory.
    damaged = bake("SplitInner8", 8, rejected, "slim")
    index = damaged.index("--python")
    damaged[index:index] = ["--python-expr", 'import bpy; '
                            'ref=bpy.data.objects["SplitInner8"].data.shape_keys.reference_key.data; '
                            'ref[1].co=ref[0].co']
    result = run(damaged, expected=1)
    if rejected.exists() or "Invalid basis triangle" not in result.stdout + result.stderr:
        raise SystemExit("Malformed reference shape was not rejected")
    for preset, reason in [(None, "require --shape-preset"), ("bodyOnly", "SplitInner8"),
                           ("missing", "SplitArm8"), ("masked", "unsupported preset"),
                           ("incompatible", "Fit outside limits"), ("opened", "open at bind"),
                           ("collapsed", "Collapsed or reversed"), ("../bad", "ASCII shape preset")]:
        result = run(bake("SplitInner8", 8, rejected, preset), expected=2 if preset == "../bad" else 1)
        if rejected.exists() or reason not in result.stdout + result.stderr:
            raise SystemExit(f"Wrong rejection of {preset}: {result.stdout}{result.stderr}")
    run(bake("SplitInner8", 8, good, "incompatible"), expected=1)
    recovered = directory / "preset-recovered.json"
    run(bake("SplitInner8", 8, recovered, "slim"))
    if good.read_bytes() != before or recovered.read_bytes() != before:
        raise SystemExit("Failed preset damaged the last build or prevented recovery")


def verify(blender, demo, directory):
    source = directory / "source.blend"
    first = directory / "first.json"
    second = directory / "second.json"
    setup = directory / "make-fixture.py"
    setup.write_text(FIXTURE, encoding="utf-8")
    exporter = Path(__file__).resolve().with_name("export-blender-rig.py")
    base = [blender, "--background", "--factory-startup", "--disable-autoexec"]
    run([*base, "--python-exit-code", "1", "--python", setup, "--", source])
    export = [*base, source, "--python-exit-code", "1", "--python", exporter, "--",
              "--mesh", "Panel", "--armature", "Rig", "--skeleton-id", "77",
              "--first-frame", "1", "--last-frame", "3", "--output"]
    run([*export, first])
    run([*export, second])
    before = first.read_bytes()
    if before != second.read_bytes():
        raise SystemExit("Repeated exports differ")
    run([*export, first], expected=1)
    if before != first.read_bytes():
        raise SystemExit("Existing export was overwritten")
    report = json.loads(run([demo, "--rig-pack-check", first]).stdout)
    if (report["joints"], report["vertices"], report["keyframes"], report["endpointsDiffer"]) != (2, 4, 6, True):
        raise SystemExit(f"Unexpected rig inspection: {report}")
    if abs(report["durationSeconds"] - 2 / 24) > 1e-8:
        raise SystemExit(f"Incorrect timeline duration: {report}")
    asset = json.loads(before)
    child = asset["clip"]["tracks"][1]["keys"]
    local_delta = [child[-1]["local"][i] - child[0]["local"][i] for i in range(3)]
    global_delta = rotate(local_delta, asset["joints"][0]["rest"][3:7])
    if max(abs(a - b) for a, b in zip(global_delta, [0, 0.6, 0])) > 1e-5:
        raise SystemExit(f"Blender Z-up motion did not become AEGIS Y-up motion: {global_delta}")
    verify_fit(base, source, exporter, demo, directory)
    print(f"Blender export and rig inspection passed: {first}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("blender", type=Path)
    parser.add_argument("demo", type=Path)
    parser.add_argument("--output-dir", type=Path, help="new directory for retained synthetic evidence")
    args = parser.parse_args()
    if args.output_dir is None:
        with tempfile.TemporaryDirectory() as temporary:
            verify(args.blender.resolve(), args.demo.resolve(), Path(temporary))
    else:
        args.output_dir.mkdir()
        verify(args.blender.resolve(), args.demo.resolve(), args.output_dir.resolve())


if __name__ == "__main__":
    main()
