"""Run with background Blender and --python-exit-code 1. No files written."""
import runpy
from pathlib import Path

import bpy

lathe = runpy.run_path(str(Path(__file__).with_name("blender_lathe.py")))["lathe"]
good = [(0.1, 0), (0.2, 0.3), (0.15, 0.4)]
before = len(bpy.data.meshes)
for profile, segments, cap in [(good, 8, 43), (good, 2, 44), (good, 129, 44),
                               (good[::-1], 8, 44), ([(0.2, 0), (float("nan"), 1)], 8, 44)]:
    try:
        lathe("Rejected", profile, segments, cap)
    except ValueError:
        continue
    raise AssertionError("accepted invalid input")
assert len(bpy.data.meshes) == before
mesh = lathe("Recovered", good, 8, 44)
mesh.calc_loop_triangles()
assert len(mesh.loop_triangles) == 44
assert all(tri.area > 0 for tri in mesh.loop_triangles)
assert all(0 <= x <= 1 for pair in mesh.uv_layers.active.data for x in pair.uv)
assert mesh.polygons[-2].normal.z < -0.99 and mesh.polygons[-1].normal.z > 0.99
print("Lathe bounds, rejection, recovery and UVs passed")
