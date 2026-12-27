"""Original engine-owned metric street and fitted shop, for repeatable offline cooks.

Run in a fresh Blender background process, with --factory-startup and
--disable-autoexec. Integer authoring coordinates are in 1/32 m units.
The opaque panes are material and geometry controls, not a glass renderer.
"""
from pathlib import Path
import runpy
import sys

import bpy


BRICK, TRIM, PANE, STONE, WOOD, CREAM, TRIM_COPY = range(7)


def street(box):
    # Paired narrow shop fronts, inset windows, door stiles, fan lights
    # and a broken rhythm of awning brackets along the lower cornice.
    box((-180, -176, -6), (180, -62, -4), STONE)
    box((-180, -62, -6), (180, 38, 0), STONE)
    for x in range(-180, 180, 30):
        box((x, -66, -4), (x + 29, -62, 1), CREAM)
    for x in (-82, 82):
        def part(lo, hi, mat):
            box((x + lo[0], *lo[1:]), (x + hi[0], *hi[1:]), mat)
        part((-82, 0, 0), (82, 8, 142), BRICK)
        part((-82, -4, 0), (82, 0, 12), STONE)
        part((-81, -5, 87), (81, 0, 105), TRIM)
        part((-83, -9, 106), (83, 6, 110), CREAM)
        part((-82, -4, 137), (82, 9, 143), CREAM)
        part((-79, -31, 83), (79, -4, 86), TRIM_COPY)
        for s in (-72, -16, 16, 72):
            part((s - 1, -29, 80), (s + 1, -4, 83), WOOD)
        for s in (-49, 49):
            part((s - 24, -3, 16), (s + 24, 0, 77), PANE)
            part((s - 27, -9, 12), (s + 27, 0, 16), CREAM)
            part((s - 25, -5, 60), (s + 25, -3, 62), TRIM)
            for post in (-24, 0, 24):
                part((s + post - 1, -5, 16), (s + post + 1, -3, 77), TRIM)
            part((s - 21, -2, 113), (s + 21, 0, 134), PANE)
            part((s - 1, -4, 113), (s + 1, -2, 134), CREAM)
        part((-17, -5, 0), (17, 0, 76), WOOD)
        part((-14, -6, 24), (14, -5, 70), PANE)
        part((12, -8, 29), (13, -6, 43), CREAM)
        part((-19, -14, 0), (19, -5, 3), STONE)
    for x in (-138, 138):
        box((x - 4, -54, 0), (x + 4, -46, 10), STONE)
        box((x - 2, -52, 10), (x + 2, -48, 111), TRIM)
        box((x - 8, -58, 111), (x + 8, -42, 114), TRIM)
        box((x - 5, -55, 114), (x + 5, -45, 128), CREAM)
        box((x - 7, -57, 128), (x + 7, -43, 130), TRIM_COPY)
    for x in (-108, -44, 20, 84):
        box((x, -131, -4), (x + 31, -128, -3), CREAM)


def shop(box):
    # A six-metre room, with an open 1.5 m door, display joinery
    # and a serving counter with a clear aisle to the right.
    box((-100, -96, -4), (100, 100, 0), STONE)
    box((-100, 96, 0), (100, 100, 104), BRICK)
    box((-100, -96, 0), (-96, 96, 104), CREAM)
    box((96, -96, 0), (100, 96, 104), CREAM)
    box((-96, -96, 0), (-24, -92, 104), BRICK)
    box((24, -96, 0), (96, -92, 104), BRICK)
    box((-24, -96, 77), (24, -92, 104), WOOD)
    box((-100, -96, 104), (100, 100, 108), CREAM)
    for x in (-72, -24, 24, 72):
        box((x - 1, 82, 0), (x + 1, 96, 87), TRIM)
    for z in (10, 29, 48, 67, 86):
        box((-71, 81, z), (71, 96, z + 1), WOOD)
        box((-71, 80, z - 1), (71, 81, z + 1), TRIM_COPY)
    for shelf, z in enumerate((11, 30, 49, 68)):
        for column, x in enumerate((-68, -55, -39, -19, -7, 9, 30, 42, 56)):
            mark = (shelf * 7 + column) % 5
            height = 7 + (3 * mark + column) % 9
            box((x, 83, z), (x + 8 + (mark % 3), 93, z + height),
                (PANE, WOOD, TRIM_COPY, CREAM, STONE)[mark])
    box((-70, 18, 0), (40, 42, 30), WOOD)
    box((-72, 16, 30), (42, 44, 33), STONE)
    box((-70, 17, 0), (40, 18, 4), TRIM)
    for x in range(-68, 39, 6):
        box((x, 16, 4), (x + 2, 18, 30), TRIM_COPY)
    for x in (-49, -10, 29):
        box((x - 1, 27, 72), (x + 1, 29, 104), TRIM)
        box((x - 7, 21, 68), (x + 7, 35, 72), TRIM)
        box((x - 5, 23, 66), (x + 5, 33, 68), CREAM)
    box((-54, 21, 33), (-28, 38, 44), CREAM)
    box((-44, 21, 44), (-38, 38, 45), WOOD)
    box((18, 28, 33), (32, 39, 34), TRIM)
    box((23, 32, 34), (27, 35, 39), TRIM)
    box((15, 32, 39), (35, 34, 51), PANE)
    for y in (-41, 8, 57):
        box((94, y - 16, 30), (96, y + 16, 76), WOOD)
        box((93, y - 14, 32), (94, y + 14, 74), PANE)

def build(name, layout, out, helpers):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.unit_settings.system = "METRIC"
    scene.unit_settings.length_unit = "METERS"
    scene.unit_settings.scale_length = 1.0
    positions, quads, slots = [], [], []

    def box(lo, hi, slot):
        if not all(a < b for a, b in zip(lo, hi, strict=True)):
            raise ValueError("Empty box in " + name)
        helpers["box"](positions, quads, slots, tuple(i / 32 for i in lo), tuple(i / 32 for i in hi), slot)

    layout(box)
    if not 60 <= len(quads) <= 792:
        raise ValueError("Unexpected number of source panels")
    # A separate authored centre on every panel. Flat shading and UV
    # islands keep the boundaries, including hard edges, split at export.
    triangles = []
    for face in quads:
        center = len(positions)
        positions.append(tuple(sum(positions[i][axis] for i in face) / 4 for axis in range(3)))
        for i, vertex in enumerate(face):
            triangles.append((center, vertex, face[(i + 1) % 4]))
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(positions, [], triangles)
    if mesh.validate():
        raise ValueError("Invalid triangulation")
    mesh.update()
    uv = mesh.uv_layers.new(name="UVMap")
    corners = [(0, 0), (1, 0), (1, 1), (0, 1)]
    for index, (label, color, metal, rough) in enumerate([
            ("Terracotta", (.36, .14, .075), 0, .84),
            ("Enamel", (.035, .14, .12), .36, .32),
            ("Ink", (.022, .048, .067), .65, .18),
            ("Limestone", (.32, .31, .28), 0, .80),
            ("Walnut", (.28, .12, .042), 0, .49),
            ("Porcelain", (.88, .73, .46), 0, .41),
            ("Shelf edges", (.035, .14, .12), .36, .32)]):
        if index not in slots:
            raise ValueError("Unused material " + label)
        mat = bpy.data.materials.new(label)
        mat.use_nodes = True
        mat.use_backface_culling = True
        shader = mat.node_tree.nodes.get("Principled BSDF")
        shader.inputs["Base Color"].default_value = (*color, 1)
        shader.inputs["Metallic"].default_value = metal
        shader.inputs["Roughness"].default_value = rough
        mesh.materials.append(mat)
    for face in mesh.polygons:
        panel, corner = divmod(face.index, 4)
        face.material_index = slots[panel]
        face.use_smooth = False
        mapping = ((0.5, 0.5), corners[corner], corners[(corner + 1) % 4])
        for loop, st in zip(face.loop_indices, mapping, strict=True):
            uv.data[loop].uv = st
    obj = bpy.data.objects.new(name, mesh)
    scene.collection.objects.link(obj)
    obj.select_set(True)
    bpy.context.view_layer.objects.active = obj
    if bpy.ops.wm.save_as_mainfile(filepath=str(out / f"{name}.blend")) != {"FINISHED"}:
        raise ValueError("Failed to save " + name)
    bpy.ops.wm.open_mainfile(filepath=str(out / f"{name}.blend"), load_ui=False, use_scripts=False)
    saved = bpy.data.objects[name]
    if (len(bpy.context.scene.objects) != 1 or len(saved.data.polygons) != len(triangles)
            or len(saved.data.materials) != 7 or len(saved.data.uv_layers) != 1
            or any(face.area <= 0 for face in saved.data.polygons)):
        raise ValueError("Reopened scene did not match the source")
    saved.select_set(True)
    bpy.context.view_layer.objects.active = saved
    result = bpy.ops.export_scene.gltf(filepath=str(out / f"{name}.glb"), export_format="GLB",
                                       export_animations=False, use_selection=True, export_yup=True)
    if result != {"FINISHED"}:
        raise ValueError("Failed to export " + name)
    helpers["write_static_gltf"](name, out / f"{name}.glb", out)
    print("AEGIS original fixture", name, len(quads) // 6, "parts", len(triangles), "triangles")


def main():
    options = sys.argv[:sys.argv.index("--")]
    if not bpy.app.background or not {"--disable-autoexec", "--factory-startup"}.issubset(options):
        raise ValueError("Use a fresh background Blender with automatic execution disabled")
    folder, = sys.argv[sys.argv.index("--") + 1:]
    out = Path(folder)
    if not out.is_absolute():
        raise ValueError("Expected an absolute new output directory")
    out.mkdir(mode=0o700)
    helpers = runpy.run_path(str(Path(__file__).with_name("generate-blender-storefront.py")))
    for name, layout in (("street", street), ("shop", shop)):
        build(name, layout, out, helpers)


if __name__ == "__main__":
    main()
