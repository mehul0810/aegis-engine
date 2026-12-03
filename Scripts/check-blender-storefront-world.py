#!/usr/bin/env python3
"""Verify a reopened composition has two linked instances of the same source."""
import math
from pathlib import Path
import sys
import bpy

if not bpy.app.background or not ({"--disable-autoexec", "-Y"} & set(sys.argv[:sys.argv.index("--")])):
    raise ValueError("Background mode and disabled autoexec required")
folder, scale = sys.argv[sys.argv.index("--") + 1:]
folder = Path(folder).resolve(strict=True)
if Path(bpy.data.filepath).resolve() != folder / "world.blend":
    raise ValueError("Wrong saved world")
a = bpy.data.objects["Cell 0 storefront"]
b = bpy.data.objects["Cell 1 storefront"]
if a.instance_type != "COLLECTION" or b.instance_type != "COLLECTION" or a.instance_collection != b.instance_collection:
    raise ValueError("Expected two instances of one shared collection")
collection = a.instance_collection
if not collection.library or Path(bpy.path.abspath(collection.library.filepath)).resolve() != folder / "storefront.blend":
    raise ValueError("Wrong linked source")
if tuple(a.location) != (0, 0, 0) or tuple(b.location) != (12, 0, 0):
    raise ValueError("Cell placements changed")
obj = collection.objects.get("storefront")
if not obj or len(obj.data.polygons) != 36:
    raise ValueError("Linked source geometry missing")
vertices = obj.data.vertices[24:32]
width = max(v.co.x for v in vertices) - min(v.co.x for v in vertices)
if not math.isclose(width, 5.2 * float(scale), rel_tol=0, abs_tol=1e-5):
    raise ValueError("Linked storefront sign does not match expected source edit")
graph = bpy.context.evaluated_depsgraph_get()
positions = [round(i.matrix_world.translation.x, 4) for i in graph.object_instances
             if i.is_instance and i.object.original.name == "storefront"]
if sorted(positions) != [0.0, 12.0]:
    raise ValueError("Expected two evaluated shared source instances")
print(f"LINKED_WORLD source={collection.library.filepath} cells=0,12 signWidth={width:.5f} evaluated=2")
