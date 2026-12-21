"""Build an original rig headlessly in Blender and verify its AEGIS export."""

import argparse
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

def sleeve(name, sides, thickness, defect=""):
    vertices, faces = [], []
    for ring in range(5):
        radius = 0.055 - 0.003 * ring + thickness
        for i in range(sides):
            a = 2 * math.pi * i / sides
            vertices.append((0.2 + radius * math.cos(a), radius * math.sin(a), 0.1 * (ring - 2)))
            if ring:
                u = (ring - 1) * sides + i
                v = (ring - 1) * sides + (i + 1) % sides
                faces.extend([(u, v, v + sides), (u, v + sides, u + sides)])
    if defect == "topology":
        faces.reverse()
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(vertices, [], faces)
    mesh.update()
    mesh.materials.append(bpy.data.materials["Copper"])
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.collection.objects.link(obj)
    root, tip = (obj.vertex_groups.new(name=n) for n in ("Root", "Tip"))
    for i in range(len(vertices)):
        if defect == "weights" and i == 0:
            continue
        blend = 0 if defect == "motion" else min(1, max(0, (i // sides - 1) / 2))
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
for defect in ("topology", "binding", "weights", "motion", "moved", "inside", "loose"):
    sleeve(defect, 8, {"inside": -0.002, "loose": 0.02}.get(defect, 0.004), defect)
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

    def command(mesh, sides, path, last="4", low="1"):
        return [*base, sleeves, "--python-exit-code", "1", "--python", exporter, "--",
                "--mesh", mesh, "--armature", "Rig", "--skeleton-id", "77",
                "--first-frame", "1", "--last-frame", last, "--fit-body", f"Arm{sides}",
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
