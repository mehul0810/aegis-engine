#!/usr/bin/env python3
"""Create two original, synthetic Blender source assets and embedded glTF exports.

Run in a fresh background Blender with --disable-autoexec:
  blender --background --factory-startup --disable-autoexec --python-exit-code 1 \
    --python Scripts/generate-blender-storefront.py -- NEW_DIRECTORY 1.0
The positive scalar changes only the storefront sign; it is not a world generator.
"""
import math
import base64
import json
from pathlib import Path
import struct
import sys

import bpy


def box(mesh_vertices, mesh_faces, material_ids, low, high, index):
    x0, y0, z0 = low
    x1, y1, z1 = high
    start = len(mesh_vertices)
    mesh_vertices.extend([(x0,y0,z0),(x1,y0,z0),(x1,y1,z0),(x0,y1,z0),
                          (x0,y0,z1),(x1,y0,z1),(x1,y1,z1),(x0,y1,z1)])
    mesh_faces.extend(tuple(start + x for x in face) for face in
                      [(0,3,2,1),(4,5,6,7),(0,1,5,4),(1,2,6,5),(2,3,7,6),(3,0,4,7)])
    material_ids.extend([index] * 6)


def create(name, geometry, out):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.unit_settings.system = "METRIC"
    scene.unit_settings.length_unit = "METERS"
    scene.unit_settings.scale_length = 1.0
    vertices, faces, ids = [], [], []
    for low, high, material_index in geometry:
        box(vertices, faces, ids, low, high, material_index)
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(vertices, [], faces)
    if mesh.validate() or not mesh.polygons:
        raise ValueError("Invalid fixture geometry")
    mesh.update()
    uv_layer = mesh.uv_layers.new(name="UVMap")
    for polygon in mesh.polygons:
        normal = polygon.normal
        if abs(normal.x) >= abs(normal.y) and abs(normal.x) >= abs(normal.z):
            axes = (1, 2)
        elif abs(normal.y) >= abs(normal.z):
            axes = (0, 2)
        else:
            axes = (0, 1)
        coordinates = [mesh.vertices[mesh.loops[loop_index].vertex_index].co
                       for loop_index in polygon.loop_indices]
        low = [min(coordinate[axis] for coordinate in coordinates) for axis in axes]
        high = [max(coordinate[axis] for coordinate in coordinates) for axis in axes]
        if any(high[index] - low[index] <= 1e-8 for index in range(2)):
            raise ValueError("Fixture face cannot produce a non-degenerate UV mapping")
        for loop_index, coordinate in zip(polygon.loop_indices, coordinates, strict=True):
            uv_layer.data[loop_index].uv = tuple(
                (coordinate[axis] - low[index]) / (high[index] - low[index])
                for index, axis in enumerate(axes)
            )
    for material_name, color in (("Brick", (.32,.13,.065,1)), ("Trim", (.04,.13,.11,1)),
                                 ("Window", (.03,.07,.10,1))):
        mat = bpy.data.materials.new(material_name)
        mat.use_nodes = True
        mat.use_backface_culling = True
        shader = mat.node_tree.nodes.get("Principled BSDF")
        shader.inputs["Base Color"].default_value = color
        shader.inputs["Roughness"].default_value = .7
        mesh.materials.append(mat)
    for face, index in zip(mesh.polygons, ids, strict=True):
        face.material_index = index
    obj = bpy.data.objects.new(name, mesh)
    asset_collection = bpy.data.collections.new("Reusable " + name)
    scene.collection.children.link(asset_collection)
    asset_collection.objects.link(obj)
    obj.select_set(True)
    bpy.context.view_layer.objects.active = obj
    bpy.context.preferences.filepaths.save_version = 0
    if bpy.ops.wm.save_as_mainfile(filepath=str(out / f"{name}.blend")) != {"FINISHED"}:
        raise ValueError("Could not save source")


def export(name, source, out):
    if name not in ("storefront", "prop") or Path(bpy.data.filepath).resolve() != source.resolve(strict=True):
        raise ValueError("Wrong source or asset")
    if source.name != name + ".blend" or bpy.data.objects.get(name) is None:
        raise ValueError("Source name does not match the selected asset")
    out.mkdir()
    bpy.ops.object.select_all(action="DESELECT")
    obj = bpy.data.objects[name]
    obj.select_set(True)
    bpy.context.view_layer.objects.active = obj
    glb = out / f"{name}.glb"
    if bpy.ops.export_scene.gltf(filepath=str(glb), export_format="GLB", export_animations=False,
                                 use_selection=True, export_yup=True) != {"FINISHED"}:
        raise ValueError("Could not export glTF")
    write_static_gltf(name, glb, out)


def write_static_gltf(name, glb, out):
    # Blender 5.3 removed GLTF_EMBEDDED. This fixture has no image chunks:
    # transfer its single GLB buffer to a self-contained glTF data URI.
    raw = glb.read_bytes()
    magic, version, total, json_len, json_type = struct.unpack_from("<4sIII4s", raw)
    if (magic, version, total, json_type) != (b"glTF", 2, len(raw), b"JSON"):
        raise ValueError("Unexpected GLB header")
    doc = json.loads(raw[20:20 + json_len])
    if doc.get("asset", {}).get("version") != "2.0":
        raise ValueError("Expected glTF 2.0 JSON")
    offset = 20 + json_len
    bin_len, bin_type = struct.unpack_from("<I4s", raw, offset)
    if bin_type != b"BIN\0" or offset + 8 + bin_len != len(raw) or len(doc.get("buffers", [])) != 1:
        raise ValueError("Expected exactly one GLB buffer and no additional chunks")
    binary = raw[offset + 8:offset + 8 + doc["buffers"][0]["byteLength"]]
    doc["buffers"][0]["uri"] = "data:application/octet-stream;base64," + base64.b64encode(binary).decode()
    if (len(doc.get("scenes", [])) != 1 or len(doc.get("nodes", [])) != 1
            or len(doc.get("meshes", [])) != 1
            or not doc["buffers"][0]["uri"].startswith("data:application/octet-stream;base64,")):
        raise ValueError("Expected one static mesh in a self-contained glTF 2.0 JSON export")
    if any("TEXCOORD_0" not in primitive.get("attributes", {})
           for primitive in doc["meshes"][0].get("primitives", [])):
        raise ValueError("Expected UV set 0 on every exported primitive")
    if any("COLOR_0" in primitive.get("attributes", {})
           for primitive in doc["meshes"][0].get("primitives", [])):
        raise ValueError("Vertex colors are not supported by the current static mesh compiler")
    # The AEGIS lab compiler accepts a deliberately smaller glTF subset. Only
    # discard explicitly known, non-rendering exporter labels and bounds.
    for item in (*doc["nodes"], *doc["scenes"], *doc["meshes"], *doc["materials"]):
        item.pop("name", None)
    for accessor in doc["accessors"]:
        accessor.pop("min", None)
        accessor.pop("max", None)
    for mat in doc["materials"]:
        if mat.get("doubleSided", False):
            raise ValueError("Fixture material unexpectedly uses double-sided rendering")
        mat.pop("doubleSided", None)
    (out / f"{name}.gltf").write_text(json.dumps(doc, sort_keys=True, separators=(",", ":")), encoding="utf-8")


def assemble(out):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    source = out / "storefront.blend"
    with bpy.data.libraries.load(str(source), link=True, relative=True) as (available, requested):
        if "Reusable storefront" not in available.collections:
            raise ValueError("Storefront collection missing from source")
        requested.collections = ["Reusable storefront"]
    collection = requested.collections[0]
    for index, location in enumerate(((0, 0, 0), (12, 0, 0))):
        instance = bpy.data.objects.new(f"Cell {index} storefront", None)
        instance.instance_type = "COLLECTION"
        instance.instance_collection = collection
        instance.location = location
        bpy.context.scene.collection.objects.link(instance)
    if bpy.ops.wm.save_as_mainfile(filepath=str(out / "world.blend"), relative_remap=True) != {"FINISHED"}:
        raise ValueError("Could not save linked authoring world")


def main():
    if not bpy.app.background or not ({"--disable-autoexec", "-Y"} & set(sys.argv[:sys.argv.index("--")])):
        raise ValueError("Requires background mode with autoexec disabled")
    args = sys.argv[sys.argv.index("--") + 1:]
    if len(args) == 4 and args[0] == "export":
        _, name, source, out = args
        export(name, Path(source), Path(out))
        return
    folder, width = args
    out = Path(folder)
    value = float(width)
    if not out.is_absolute() or not math.isfinite(value) or not .8 <= value <= 1.2:
        raise ValueError("Expected absolute new directory and sign scale in [0.8, 1.2]")
    out.mkdir()
    sign = 2.6 * value
    create("storefront", [
        ((-3,-.4,0),(-.7,.1,3),0), ((.7,-.4,0),(3,.1,3),0),
        ((-.7,-.4,2.4),(.7,.1,3),0),
        ((-sign,-.46,2.6),(sign,.16,2.83),1),
        ((-2.6,.1,1),(-1.05,.15,2.35),2), ((1.05,.1,1),(2.6,.15,2.35),2),
    ], out)
    create("prop", [((-.25,-.25,0),(.25,.25,1.0),1)], out)
    assemble(out)
    print("Created original metric source assets and embedded exports in", out)


if __name__ == "__main__":
    main()
