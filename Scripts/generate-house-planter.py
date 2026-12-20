"""Original metric stoneware and tropical planting for the Courtyard House sample."""
from math import cos, sin, pi, tau
from pathlib import Path
import runpy
import sys

import bpy


def create(path):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.context.scene.unit_settings.system = "METRIC"
    vertices, faces, materials = [], [], []

    def stitch(a, b, material, closed=True):
        for i in range(len(a) if closed else len(a)-1):
            j = (i+1) % len(a)
            faces.append((a[i], a[j], b[j], b[i]))
            materials.append(material)

    # Recessed foot, fluted belly, rolled lip, inside reveal and potting medium.
    rings = []
    for height, radius, flute, finish in [
        (0,.18,0,0), (.032,.18,0,1), (.044,.204,0,0), (.09,.216,.007,0),
        (.39,.276,.011,0), (.485,.278,.009,0), (.5,.278,0,0), (.516,.286,0,1),
        (.538,.279,0,0), (.538,.255,0,0), (.487,.249,0,0), (.494,.056,0,2)
    ]:
        ring = []
        for i in range(48):
            theta = i*tau/48
            r = radius + (-1)**i * flute
            ring.append(len(vertices))
            vertices.append((r*cos(theta), r*sin(theta), height))
        if rings:
            stitch(rings[-1], ring, finish)
        rings.append(ring)
    # Fan caps prevent narrow slivers at the edge of the soil disk.
    for ring, height, finish in [(rings[0][::-1],0,0), (rings[-1],.494,2)]:
        center = len(vertices)
        vertices.append((0,0,height))
        for index, a in enumerate(ring):
            faces.append((a,ring[(index+1)%len(ring)],center))
            materials.append(finish)

    # Curved leaf sections with a pleated central vein, lateral curl and tapered tips.
    for i in range(19):
        az = i*2.399963
        reach = .56 - .021*i + .054*cos(i*4)
        rise = .52 + .04*i + .08*sin(i*2)
        drop = .44 - .019*i
        previous = None
        for k in range(9):
            t = k/8
            theta = az + .28*t*t*sin(az)
            r = .033 + reach*t**1.4
            z = .485 + rise*t - drop*t**3
            half = .006 + (.074+.023*cos(i))*max(0, sin(pi*(t-.21)/.79))**.78
            row = []
            for u in [-1,0,1]:
                lift = half*(.32*abs(u)+.24*u*sin(az+5*t))
                row.append(len(vertices))
                vertices.append((r*cos(theta)-u*half*sin(theta),
                                 r*sin(theta)+u*half*cos(theta),z+lift))
            if previous:
                stitch(previous,row,3 if k < 3 else 4+i%3,False)
            previous = row

    mesh = bpy.data.meshes.new("Fluted stoneware and foliage")
    mesh.from_pydata(vertices, [], faces)
    if mesh.validate():
        raise ValueError("Invalid planter geometry")
    mesh.update()
    uv = mesh.uv_layers.new(name="UVMap")
    for name, rgb, roughness in [
        ("Kiln ivory", (.59,.46,.31), .48), ("Iron glaze", (.13,.056,.022), .28),
        ("Compost", (.039,.018,.009), .96), ("Stem", (.135,.21,.026), .69),
        ("Laurel", (.028,.134,.031), .43), ("Young growth", (.12,.28,.033), .52),
        ("Forest", (.016,.076,.023), .38)
    ]:
        mat = bpy.data.materials.new(name)
        mat.use_nodes = True
        mat.use_backface_culling = True
        shader = mat.node_tree.nodes.get("Principled BSDF")
        shader.inputs["Base Color"].default_value = (*rgb,1)
        shader.inputs["Roughness"].default_value = roughness
        mesh.materials.append(mat)
    for face, index in zip(mesh.polygons, materials, strict=True):
        face.material_index = index
        face.use_smooth = index >= 3
        for loop in face.loop_indices:
            x,y,z = vertices[mesh.loops[loop].vertex_index]
            uv.data[loop].uv = (.5+.6*x, z/2)
    obj = bpy.data.objects.new("Planter",mesh)
    bpy.context.scene.collection.objects.link(obj)
    bpy.ops.wm.save_as_mainfile(filepath=str(path))


if __name__ == "__main__":
    destination = Path(sys.argv[sys.argv.index("--")+1]).resolve()
    destination.mkdir()
    source = destination / "planter.blend"
    create(source)
    bpy.ops.wm.open_mainfile(filepath=str(source),load_ui=False,use_scripts=False)
    plant = bpy.data.objects["Planter"]
    print("Reopened",tuple(plant.dimensions),len(plant.data.loop_triangles))
    glb = destination / "planter.glb"
    bpy.ops.export_scene.gltf(filepath=str(glb), export_format="GLB", export_animations=False, export_yup=True)
    exporter = runpy.run_path(str(Path(__file__).with_name("generate-blender-storefront.py")))
    exporter["write_static_gltf"]("planter",glb,destination)
