"""Offline-only Blender cook for Courtyard House portraits and potted foliage. See courtyard-house.md."""
import base64
import hashlib
import json
import math
from pathlib import Path
import struct
import subprocess
import sys
import zipfile

import bpy
import bmesh
from mathutils import Vector

PINS = {
    'potted_plant_04/leaf.jpg': '8693a971557fbafb12a24a2e23c1a04ab6b04ecdc4d26808c5ad3516a4971f24',
    'potted_plant_04/potted_plant_04.bin': '158c1d27503d4845eb3573f00c01ae3f4f77f1d6ca8754c67bf1762745946f7f',
    'potted_plant_04/potted_plant_04_1k.gltf': 'b3a3bc3e97da75844999c4da07b7104b6c023f729a7c045979929b9504184339',
    'base.obj': '8e761e6624b8f54536409135d1636da63b32486a90d4897f84e121d144f6fb4c',
    'eyes.obj': '783fe1e6331162c876520b4c2bed7a8ca06354ca15497e8ebd68bb1b59f4d3de',
    'eyes.mhclo': '68582e28e9176cba7cfcf35208f671b6201b8d1bc95c32decff61a3160ec34d8',
    'asian-female-young.target': '095fe79694fa19e1fe98d93009ec116199bd524e081c640351a10eccf2cca1eb',
    'asian-male-young.target': 'ed2e8c191cb6b87b4a2d97c80486acb2604fa549316c7aa2a738a5d5a14334dc',
    'caucasian-female-young.target': '118379f6e8ba9266247fdb8788a20e1df40a239f97ced0b9905bcbcc74f6e820',
    'caucasian-male-young.target': '70e228ba7164737dae664454394536fc5935fa48d333c1a97d77e2dc6eacc5f5',
    'system.zip': 'b542127a8e25547c7c29c19f2d1d2adb9a664c80396ecd694095dbc8028a0107',
}


def verify(root):
    for name, expected in PINS.items():
        with (root / name).open('rb') as stream:
            if (root / name).stat().st_size > (300_000_000 if name == 'system.zip' else 2_000_000):
                raise ValueError('Oversized ' + name)
            check = hashlib.sha256()
            while chunk := stream.read(65536):
                check.update(chunk)
            if check.hexdigest() != expected:
                raise ValueError('Unrecognized ' + name)


def geometry(text, group=None):
    points, coords, faces = [], [], []
    current = None
    for line in text.splitlines():
        if line.startswith('v '):
            points.append(Vector(tuple(map(float, line.split()[1:4]))))
        elif line.startswith('vt '):
            coords.append(tuple(map(float, line.split()[1:3])))
        elif line.startswith('g '):
            current = line.split()[1]
        elif line.startswith('f ') and (group is None or group == current):
            face = []
            for item in line.split()[1:]:
                i, j = item.split('/')[:2]
                face.append((int(i)-1, coords[int(j)-1]))
            faces.append(face)
    return points, faces


def fitted(text, points):
    # The bundled accessories use either a direct vertex or barycentric
    # binding, plus offsets scaled along the three anatomical landmarks.
    scales = Vector((1, 1, 1))
    result = []
    for line in text.splitlines():
        fields = line.split()
        if not fields:
            continue
        if fields[0] in ('x_scale', 'y_scale', 'z_scale'):
            axis = 'xyz'.index(fields[0][0])
            a, b = points[int(fields[1])], points[int(fields[2])]
            scales[axis] = abs(a[axis]-b[axis])/float(fields[3])
        elif fields[0].isdigit():
            if len(fields) == 1:
                result.append(points[int(fields[0])])
            elif len(fields) == 9:
                p = Vector(tuple(map(float, fields[6:]))) * scales
                for i in range(3):
                    p += points[int(fields[i])] * float(fields[3+i])
                result.append(p)
            else:
                raise ValueError('Unexpected binding')
    return result


def texture(data, size, face=False):
    # Keep the facial island in the left 3/4, the other UV islands on the right
    # for ears, neck, mouth and other small islands.
    scale = 'flags=area+accurate_rnd+bitexact'
    vf = f'scale={size}:{size}:{scale}'
    if face:
        vf = ('split[a][b];[a]crop=iw*0.32:ih*0.5:iw*0.68:ih*0.25,'
              f'scale={3*size//4}:{size}:{scale}[c];[b]scale={size//4}:{size}:{scale}[d];[c][d]hstack')
    raw = subprocess.run(['ffmpeg', '-nostdin', '-v', 'error', '-threads', '1', '-i', 'pipe:0',
                          '-vf', vf, '-frames:v', '1', '-pix_fmt', 'rgba', '-f', 'rawvideo', 'pipe:1'],
                         input=data, stdout=subprocess.PIPE, timeout=30, check=True).stdout
    assert len(raw) == 4*size*size
    return {'width': size, 'height': size, 'srgbRGBA': base64.b64encode(raw).decode()}


def component(name, points, faces, limit):
    # Source Y-up, +Z toward the viewer. Author with Blender Z up.
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata([(x, -z, y) for x, y, z in points], [],
                     [[i for i, _ in face] for face in faces])
    layer = mesh.uv_layers.new()
    for poly, face in zip(mesh.polygons, faces):
        for index, (_, uv) in zip(poly.loop_indices, face):
            layer.data[index].uv = uv
    work = bmesh.new()
    work.from_mesh(mesh)
    bmesh.ops.delete(work, geom=[v for v in work.verts if not v.link_faces], context='VERTS')
    bmesh.ops.triangulate(work, faces=list(work.faces))
    work.to_mesh(mesh)
    work.free()
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.collection.objects.link(obj)
    bpy.context.view_layer.objects.active = obj
    if len(mesh.polygons) > limit:
        mod = obj.modifiers.new('Gameplay silhouette', 'DECIMATE')
        mod.ratio = limit / len(mesh.polygons)
        mod.use_collapse_triangulate = True
        bpy.ops.object.modifier_apply(modifier=mod.name)
    mesh.update()
    return obj


def pack(objects, materials, portrait_atlas=True):
    vertices, indices, parts = [], [], []
    for obj, mat in zip(objects, materials):
        mesh = obj.data
        lookup = {}
        first = len(indices)
        for tri in mesh.loop_triangles:
            if tri.area < 0.000006:
                continue
            # Keep each triangle on one island, including the crop boundary.
            face_detail = portrait_atlas and mat['id'] == 0 and all(
                0.68 <= mesh.uv_layers.active.data[j].uv.x <= 1 and
                0.25 <= mesh.uv_layers.active.data[j].uv.y <= 0.75 for j in tri.loops)
            for i in tri.loops:
                vert = mesh.vertices[mesh.loops[i].vertex_index]
                x, y, z = vert.co
                nx, ny, nz = vert.normal
                u, v = mesh.uv_layers.active.data[i].uv
                if portrait_atlas and mat['id'] == 0:
                    if face_detail:
                        u, v = 0.75*(u-0.68)/0.32, (v-0.25)*2
                    else:
                        u = 0.75+0.25*u
                key = tuple(round(k, 6) for k in (-x, z, y, -nx, nz, ny,
                                                  min(1, max(0, u)), min(1, max(0, 1-v))))
                if key not in lookup:
                    lookup[key] = len(vertices)
                    vertices.append(key)
                indices.append(lookup[key])
        parts.append(dict(indexStart=first, indexCount=len(indices)-first, material=mat['id']))
    if portrait_atlas:
        # Retain only the head islands and a bilinear filter margin in the
        # secondary strip. The source atlas also contains unrelated surfaces.
        tex = materials[0]['baseColor']
        width = tex['width']
        source = base64.b64decode(tex['srgbRGBA'])
        cropped = bytearray(source)
        start = 3*width//4
        for y in range(width):
            cropped[4*(y*width+start):4*(y+1)*width] = bytes(4*(width-start))
        for i in range(0, parts[0]['indexCount'], 3):
            uv = [vertices[j][-2:] for j in indices[i:i+3]]
            us, vs = zip(*uv)
            left = max(start, int(min(us)*width)-2)
            right = min(width, int(max(us)*width)+3)
            if left >= right:
                continue
            for y in range(max(0,int(min(vs)*width)-2), min(width,int(max(vs)*width)+3)):
                span = slice(4*(y*width+left),4*(y*width+right))
                cropped[span] = source[span]
        materials = [dict(materials[0], baseColor=dict(tex, srgbRGBA=base64.b64encode(cropped).decode())), *materials[1:]]
    data = json.dumps(dict(version=8 if portrait_atlas else 6, vertices=vertices, indices=indices, materials=materials,
                           submeshes=parts), separators=(',', ':')).encode()
    print('Pack', len(vertices), len(indices)//3, len(data), hashlib.sha256(data).hexdigest())
    if len(vertices) > 4096 or len(indices) > 12288 or len(data) > 768*1024:
        raise ValueError('Portrait budget')
    return data


def portrait(root, archive, who):
    points, faces = geometry((root/'base.obj').read_text(), 'body')
    for morph, weight in [('asian', 0.7), ('caucasian', 0.3)]:
        for line in (root/f'{morph}-{who}-young.target').read_text().splitlines():
            if line and not line.startswith('#'):
                index, *delta = line.split()
                points[int(index)] += Vector(tuple(map(float, delta))) * weight
    female = who == 'female'
    hair = 'bob02' if female else 'short04'
    brow = 'eyebrow005'
    # The neck attachment is the origin, in centimetres. Preserve both
    # orbital centres and fit the lowest neck ring inside the shirt.
    eye = sum((points[i] for i in range(13606,13614)), Vector()) / 8
    scale = 10.9 if female else 10.25
    def transform(p):
        return Vector((p.x*scale, (p.y-eye.y)*scale+10.7, (p.z-eye.z)*scale+8.5))
    skin = [face for face in faces if min(transform(points[i]).y for i,_ in face) > -5.5]
    parts = [('skin', points, skin), ('eyes', fitted((root/'eyes.mhclo').read_text(), points),
                                      geometry((root/'eyes.obj').read_text())[1])]
    for kind, item in [('eyebrows', brow), ('hair', hair)]:
        key = f'{kind}/{item}/{item}'
        coords = fitted(archive.read(key+'.mhclo').decode(), points)
        source, triangles = geometry(archive.read(key+'.obj').decode())
        if len(coords) != len(source):
            raise ValueError('Bad accessory binding')
        parts.append((kind, coords, triangles))
    materials = []
    for index, (file, size, color, rough) in enumerate([
        (f'skins/young_asian_{who}/young_lightskinned_{who}_diffuse3.png', 256,[1,0.93,0.87],0.5),
        ('eyes/materials/brown_eye.png',64,[1,1,1],0.18),
        (None,0,[0.055,0.026,0.015],0.78),
        (f'hair/{hair}/{hair}_diffuse.png',128,[0.44,0.35,0.29],0.52)]):
        mat = dict(id=index, linearColor=color, metallicRoughness=dict(metallic=0,roughness=rough))
        if file:
            mat['baseColor'] = texture(archive.read(file),size,index==0)
        if index == 1:
            mat.update(clearcoatFactor=0.98, clearcoatRoughnessFactor=0.085)
        materials.append(mat)
    result = {}
    for quality, limits in [('portrait',(2390,180,160,1250)),('distant',(825,110,65,415))]:
        objects = []
        for (name, coords, triangles), limit in zip(parts, limits):
            positions = [transform(p) for p in coords]
            for p in positions:
                if name == 'skin' and p.y < 0:
                    # Tuck the cut ring inside the narrowest shirt opening.
                    factor = min(1, (5.1+max(0,p.y+3.4)*0.85)/max(0.01,math.hypot(p.x,p.z)))
                    p.x *= factor
                    p.z *= factor
                elif name == 'hair' and female:
                    # Sweep the fringe around the temple to clear the eyes.
                    t = max(0,min(1,(17-p.y)/6)) * max(0,min(1,(p.z-5)/4))
                    angle = t * max(0,min(1,(p.y-4)/5)) * max(0,min(1,(4-p.x)/3)) * 0.59
                    c, s = math.cos(angle), math.sin(angle)
                    p.x, p.z = c*p.x-s*p.z, s*p.x+c*p.z
            obj = component(who+'-'+quality+'-'+name,positions,triangles,limit)
            if name == 'eyebrows':
                # A recessed dark oral cavity closes the backlit lip opening.
                # Reuse the dark matte finish and keep the backing behind the jaw.
                work = bmesh.new()
                work.from_mesh(obj.data)
                prior = None
                for x in [-2.35, -1.18, 0, 1.18, 2.35]:
                    depth = 10.13 - 0.235*x*x
                    a, b = [work.verts.new((x,-depth,h)) for h in (2.95,5.3)]
                    if prior:
                        c, d = prior
                        work.faces.new((c,a,b))
                        work.faces.new((c,b,d))
                    prior = a,b
                work.to_mesh(obj.data)
                work.free()
                obj.data.update()
            obj.location.x = (20 if female else -20)
            obj.location.z = 0 if quality == 'portrait' else -40
            objects.append(obj)
        result[f'{who}-{quality}'] = pack(objects,materials)
    return result


def haworthia(root):
    # Only the four pinned triangle primitives, each with identity transform.
    folder = root/'potted_plant_04'
    doc = json.loads((folder/'potted_plant_04_1k.gltf').read_text())
    data = (folder/'potted_plant_04.bin').read_bytes()
    def values(i, fmt):
        view = doc['bufferViews'][i]
        start = view['byteOffset']
        return list(struct.iter_unpack('<'+fmt, data[start:start+view['byteLength']]))
    points, faces = [], []
    for start in range(0,16,4):
        offset = len(points)
        points.extend((100*x,100*(y-0.00037538848),100*z) for x,y,z in values(start,'3f'))
        uv = [(u,1-v) for u,v in values(start+2,'2f')]  # glTF to Blender
        for tri in values(start+3,'3H'):
            faces.append([(offset+i,uv[i]) for i in tri])
    obj = component('Haworthia',points,faces,4030)
    # Collapse can move the lowest pot vertex below the source ground plane.
    bottom = min(v.co.z for v in obj.data.vertices)
    # Face the long leaves out into the garden, clear of the door jamb.
    yaw = math.radians(35)
    for vertex in obj.data.vertices:
        x, y, z = vertex.co
        vertex.co = (x*math.cos(yaw)-y*math.sin(yaw), x*math.sin(yaw)+y*math.cos(yaw), z-bottom)
    obj.data.update()
    obj.location.x = 55
    mat = dict(id=0,linearColor=[1,1,1],metallicRoughness=dict(metallic=0,roughness=0.68),
               baseColor=texture((folder/'leaf.jpg').read_bytes(),256))
    return pack([obj],[mat],portrait_atlas=False)


def main():
    root, output = map(Path,sys.argv[sys.argv.index('--')+1:])
    verify(root)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    with zipfile.ZipFile(root/'system.zip') as archive:
        results = {**portrait(root,archive,'female'), **portrait(root,archive,'male')}
    results['haworthia'] = haworthia(root)
    output.mkdir()
    for name,data in results.items():
        (output/(name+'.mesh.json')).write_bytes(data)
    bpy.ops.wm.save_as_mainfile(filepath=str(output/'CourtyardModels.blend'))


if __name__ == '__main__':
    main()
