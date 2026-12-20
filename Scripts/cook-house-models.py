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


def complexion(atlas, female):
    # Only the pinned 256 px head atlas has these landmarks. The face is
    # sideways, with the chin to the right. Keep detail fixed to the skin.
    data = bytearray(base64.b64decode(atlas['srgbRGBA']))
    assert atlas['width'] == atlas['height'] == 256
    for y in range(78, 196):
        for x in range(41, 184):
            u, v = x + 0.5, abs(y + 0.5 - 136.5)
            def patch(cx, cy, rx, ry):
                return math.exp(-((u-cx)/rx)**2 - ((v-cy)/ry)**2)

            grain = hashlib.sha256(bytes((x, y, int(female)))).digest()[0] / 255
            cheek = patch(111, 24, 11, 13)
            lid = patch(101, 19, 1.7, 8) + 0.6*patch(90, 19, 2.5, 9)
            fold = patch(129, 9 + 0.32*(u-122), 9, 1.7)
            lip = patch(137, 0, 6, 10)
            variation = (grain-0.5) * 9 * patch(112, 0, 58, 41)
            shadow = 18*lid + 11*fold + 15*patch(121, 4, 2, 5)
            if female:
                variation -= 20 * cheek if grain < 0.055 else 0
            else:
                # Short beard shadow along the jaw and above the lip.
                beard = patch(151, 19, 19, 18) + 0.8*patch(129, 5, 4, 9)
                shadow += max(0, beard-lip)*(15 + 23*grain)
            offset = 4*(256*y+x)
            for c, blush in enumerate((8, -6, -4)):
                delta = variation - shadow + blush*(cheek + 1.4*lip)
                data[offset+c] = max(0, min(255, round(data[offset+c] + delta)))
    return dict(atlas, srgbRGBA=base64.b64encode(data).decode())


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


def add_lip_contact(mesh, lip):
    # Follow the folded lip profile (centimetres) with a matte inner rim.
    # The recessed backing alone left the wet inner edge lit by the sky.
    work = bmesh.new()
    work.from_mesh(mesh)
    prior = None
    for step in range(-8, 9):
        x = step * 0.285
        half = 0.074 - 0.042*(x/2.28)**2
        fold = lip + 0.047*math.exp(-((abs(x)-0.81)/0.55)**2) - 0.034*(x/2.28)**2
        depth = 11.11 - 0.181*x*x
        # Roll the contact back into both lips to hide the lit inner edge
        # when the head turns, without widening the dark line on the face.
        rim = [work.verts.new((x, -depth+recess, fold+h))
               for h, recess in ((-0.21,0.27),(-half,0),(half,0),(0.21,0.15))]
        if prior:
            for j in range(3):
                work.faces.new((prior[j],rim[j],rim[j+1]))
                work.faces.new((prior[j],rim[j+1],prior[j+1]))
        prior = rim
    work.to_mesh(mesh)
    work.free()
    mesh.update()


def greeting(objects, lip):
    # Morph after simplification. Topology, UVs, hair and eyeballs stay fixed.
    result = []
    for original in objects:
        obj = original.copy()
        obj.data = original.data.copy()
        obj.name = original.name.replace('portrait','greeting')
        bpy.context.collection.objects.link(obj)
        obj.location.z = 40
        result.append(obj)
        if not obj.name.endswith(('skin','eyebrows')):
            continue
        for vertex in obj.data.vertices:
            # Blender axes are X across, -Y toward the viewer, Z up.
            p = vertex.co
            x, height = abs(p.x), p.z
            if height < 1.2 or height > 13 or p.y >= -5:
                continue
            front = max(0,min(1,(-p.y-5)/3.5))
            corner = math.exp(-((x-2.55)/1.36)**2 - ((height-lip)/1.9)**2)
            cheek = math.exp(-((x-3.9)/1.85)**2 - ((height-7.8)/2.45)**2)
            lower_lid = math.exp(-((x-3.1)/1.45)**2 - ((height-9.95)/0.45)**2)
            p.x += front * 0.29 * corner * max(-1,min(1,p.x))
            lift = 0.38 + 0.052*max(-1,min(1,p.x/2))
            center = math.exp(-(x/1.25)**2 - ((height-lip)/1.35)**2)
            p.z += front * (lift*corner + 0.085*center + 0.31*cheek + 0.089*lower_lid)
            p.y += front * (0.18*corner - 0.11*cheek)
        obj.data.update()
    return result


def verify_greeting(neutral, smiling):
    # Validate the emitted meshes after area culling and vertex deduplication.
    a, b = json.loads(neutral), json.loads(smiling)
    v, w = a['vertices'], b['vertices']
    indices = a['indices']
    if (any(a[key] != b[key] for key in ('indices', 'submeshes', 'materials')) or
            [p[6:] for p in v] != [p[6:] for p in w]):
        raise ValueError('Greeting changed topology or surface coordinates')
    for part in a['submeshes']:
        if part['material'] in (1, 3):
            start = part['indexStart']
            if any(v[i] != w[i] for i in indices[start:start+part['indexCount']]):
                raise ValueError('Greeting displaced eyes or hair')
    if any(p != q for p, q in zip(v, w) if p[1] <= 0):
        raise ValueError('Greeting displaced the neck socket')
    motion = max(math.dist(p[:3], q[:3]) for p, q in zip(v, w))
    if not 0.4 <= motion <= 0.8:
        raise ValueError('Expected 4–8 mm of peak expression motion')
    for i in range(0, len(indices), 3):
        normals = []
        for vertices in (v, w):
            p, q, r = (Vector(vertices[j][:3]) for j in indices[i:i+3])
            normals.append((q-p).cross(r-p))
        if normals[0].dot(normals[1]) <= 0:
            raise ValueError('Greeting flipped or collapsed a triangle')


def portrait(root, archive, who):
    points, faces = geometry((root/'base.obj').read_text(), 'body')
    for morph, weight in [('asian', 0.7), ('caucasian', 0.3)]:
        for line in (root/f'{morph}-{who}-young.target').read_text().splitlines():
            if line and not line.startswith('#'):
                index, *delta = line.split()
                points[int(index)] += Vector(tuple(map(float, delta))) * weight
    female = who == 'female'
    lip = 3.89 if female else 3.24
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
        ('eyes/materials/brown_eye.png',64,[1,1,1],0.24),
        (None,0,[0.086,0.041,0.026],0.78),
        (f'hair/{hair}/{hair}_diffuse.png',128,[0.44,0.35,0.29],0.52)]):
        mat = dict(id=index, linearColor=color, metallicRoughness=dict(metallic=0,roughness=rough))
        if file:
            mat['baseColor'] = texture(archive.read(file),size,index==0)
        if index == 0:
            mat['baseColor'] = complexion(mat['baseColor'], female)
        if index == 1:
            mat.update(clearcoatFactor=0.98, clearcoatRoughnessFactor=0.14)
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
                elif name == 'hair':
                    # Add up to 2.8 mm of forward clearance at the forehead.
                    front = max(0,min(1,(p.z-3)/4))
                    scalp = max(0,min(1,(p.y-9)/5))
                    p.z += 0.28*front*scalp
                    p.x *= 1 + 0.027*scalp
                elif name == 'eyebrows':
                    # Relax the downward slant at the bridge.
                    delta = 0.42*math.exp(-((abs(p.x)-1.38)/2.1)**2)
                    p.y += delta
                    p.z += 0.025
            obj = component(who+'-'+quality+'-'+name,positions,triangles,limit)
            if name == 'eyebrows':
                add_lip_contact(obj.data,lip)
            obj.location.x = (20 if female else -20)
            obj.location.z = 0 if quality == 'portrait' else -40
            objects.append(obj)
        result[f'{who}-{quality}'] = pack(objects,materials)
        if quality == 'portrait':
            result[f'{who}-greeting'] = pack(greeting(objects,lip),materials)
            verify_greeting(result[f'{who}-portrait'], result[f'{who}-greeting'])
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
