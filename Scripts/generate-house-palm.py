"""Author two metric palm detail levels and export the reopened Blender sources."""
from math import cos, sin, tau, pi
from pathlib import Path
import runpy
import sys

import bpy


def build(out, near):
    name = "palm-near" if near else "palm-far"
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.context.scene.unit_settings.system = "METRIC"
    points, faces, finishes = [], [], []

    def vertex(x, y, z):
        points.append((x, y, z))
        return len(points)-1

    def face(material, *indices):
        faces.append(indices)
        finishes.append(material)

    # A flared foot and irregular rings taper into the crown shaft.
    sides, levels = (10, 18) if near else (6, 6)
    for k in range(levels+1):
        t = k/levels
        radius = .117 + .094*(1-t)**8 + .034*t**6 + .013*(k % 2)
        ring = [vertex(.29*t*t + radius*cos(tau*j/sides), radius*sin(tau*j/sides), 4.4*t)
                for j in range(sides)]
        if k:
            for j in range(sides):
                face(int(k % 3 == 0), prev[j-1], prev[j], ring[j], ring[j-1])
        prev = ring

    # Keep the same rachis arcs in both exports. Individual leaflets at walking
    # distance collapse into serrated ribbons at the far level.
    for i in range(16):
        yaw = i*2.399963
        a, b = cos(yaw), sin(yaw)
        level = (i % 5)/4
        length = 2.38 - level*.86 + .17*sin(i)
        def frond(t, w, sag=0):
            r = length*t
            h = 4.35 + (2.25 + level*1.52)*t - (3.56-level)*t*t
            return vertex(.29+a*r-b*w, b*r+a*w, h-sag)
        steps = 7 if near else 4
        for k in range(steps+1):
            t = k/steps
            width = .014 + (.027 if near else .235)*sin(pi*t)
            pair = [frond(t, -width), frond(t, width)]
            if k:
                face(2+i%3, last[0],pair[0],pair[1],last[1])
            last = pair
        if near:
            for side in [-1,1]:
                for k in range(13):
                    t = .095 + .063*k
                    spread = .105 + .314*sin(pi*t)
                    face(2+(i+k//5)%3,frond(t,0),frond(t+.081,0),
                         frond(t+.142,side*spread,spread*(.68+.18*cos(i+k))))
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(points, [], faces)
    if mesh.validate():
        raise ValueError("Invalid palm")
    mesh.update()
    uv = mesh.uv_layers.new(name="UVMap")
    for title, color in [("Husk",(.18,.102,.052)),("Scars",(.091,.047,.026)),
                         ("Deep",(.025,.106,.017)),("Olive",(.107,.206,.032)),
                         ("Spring",(.161,.32,.043))]:
        mat = bpy.data.materials.new(title)
        mat.use_nodes = True
        mat.use_backface_culling = True
        shader = mat.node_tree.nodes.get("Principled BSDF")
        shader.inputs["Base Color"].default_value = (*color,1)
        shader.inputs["Roughness"].default_value = .68
        mesh.materials.append(mat)
    for polygon, finish in zip(mesh.polygons, finishes, strict=True):
        polygon.material_index = finish
        polygon.use_smooth = finish < 2
        for j in polygon.loop_indices:
            x,y,z = points[mesh.loops[j].vertex_index]
            uv.data[j].uv = (.5+x/7,z/7)
    bpy.context.scene.collection.objects.link(bpy.data.objects.new(name,mesh))
    source = out / (name + ".blend")
    bpy.ops.wm.save_as_mainfile(filepath=str(source))
    bpy.ops.wm.open_mainfile(filepath=str(source),load_ui=False,use_scripts=False)
    glb = out / (name + ".glb")
    bpy.ops.export_scene.gltf(filepath=str(glb),export_format="GLB",export_animations=False,export_yup=True)
    exporter = runpy.run_path(str(Path(__file__).with_name("generate-blender-storefront.py")))
    exporter["write_static_gltf"](name,glb,out)


if __name__ == "__main__":
    destination = Path(sys.argv[sys.argv.index("--")+1]).resolve()
    destination.mkdir()
    for detail in [True,False]:
        build(destination,detail)
