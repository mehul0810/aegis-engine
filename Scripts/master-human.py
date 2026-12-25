"""Author a standalone clothed HM08 master and export its evaluated shape keys.
Trusted local Blender input and ACL3 templates only. The templates carry the
unchanged indices, skin weights, UVs and packed material charts.
"""
import hashlib
from pathlib import Path
import runpy
import struct
import sys

import bpy
import numpy as np

lib = runpy.run_path(str(Path(__file__).with_name("character-wardrobe-blend.py")))
variants = ("F00", "F00-alt")


def sculpt(points, joints, slot):
    # Rest-space centimetres. A single smooth field across all split surfaces.
    eye = (np.array(joints[11]) + joints[21]) * .5
    x, y, z = (points - eye).T
    a = np.abs(x)
    def bell(t, w):
        return np.exp(-((t / w)**2))
    def fade(t):
        k = np.clip(t, 0, 1)
        return k*k*(3-2*k)
    front = fade((z+2)/3.3)
    head = fade((y+15)/5)*fade((15-a)/5)
    cheek = bell(a-4.2,2.45)*bell(y+3.1,2.2)
    orbit = bell(a-3.05,2.2)*bell(y+.25,1.15)
    brow = bell(a-3.1,2.6)*bell(y-1.45,1.12)
    chin = bell(y+9.7,2.15)*bell(a,3.25)
    lip = bell(y+6.68,1.16)*bell(a,3.0)
    jaw = bell(y+7.1,3.25)*fade((z+10)/6)
    # Slightly offset bridge, one higher brow, clearer lid socket and philtrum.
    nose = bell(x,1.54)*bell(y+2.3,2.3)
    cheekline = bell(a-1.55+.37*(y+4.55),.46)*bell(y+5.4,1.4)
    dx = x*(.048*jaw-.018*cheek)+front*(.065*nose+.025*lip)
    dy = front*(.021*x*brow-.17*(y+.31)*orbit+.016*x*lip-.13*chin)
    dz = front*(.16*brow-.112*orbit+.075*nose+.174*chin+.11*cheek
                -.032*cheekline-.039*bell(x,.21)*bell(y+5.48,.53)+.052*lip)
    face = np.stack((dx,dy,dz),axis=1)*head[:,None]
    # Leave palms, shoes and contact landmarks unchanged. Move the cloth
    # and underlying torso together. Shoulder centre is joint eight.
    h = points[:,1]-joints[8][1]
    waist = bell(h+25,12)
    rib = bell(h+10,10)
    mask = fade((24-a)/10)*fade((h+44)/10)*fade((7-h)/7)
    torso = np.stack((x*(.052*waist+.045*rib),0*h,
                     (points[:,2]-2)*(.033*waist-.057*rib)),axis=1)*mask[:,None]
    # Fill the dip between the front panels of the shirt and ease the
    # lateral contour. The same field affects any exposed skin at a seam.
    panel = fade((points[:,2]-3)/11)*fade((17-a)/5)*bell(h+11,7.8)
    torso[:,2] += panel*(.45*bell(a,5)-.92*bell(a-10,4))
    torso[:,0] += .036*x*bell(h+16,12)*fade((23-a)/6)
    edits = [('Orbital rim and facial planes',face),('Torso balance',torso)]
    if slot == 5:
        length = fade((6-y)/12)
        sweep = (.17*np.sin(.9*x+.48*z+.34*y) + .08*np.cos(1.61*x-.7*z))
        locks = np.stack((length*(.34+sweep),length*.24*np.sin(x+z*.32),
                          length*(.24*np.sin(.68*x+.45*y)+sweep)),axis=1)
        edits.append(('Lock rhythm',locks))
    return edits


def optical_material(maps):
    """Add an amber collarette and radial fibre relief in the iris UV islands."""
    edge, factors, pixels = maps[4]
    assert edge == 512
    atlas = np.frombuffer(pixels,np.uint8).copy().reshape((edge,edge,4))
    y,x = np.mgrid[:edge,:edge]
    for cx,cy in [(362,156),(149,362)]:
        r = np.hypot(x-cx,y-cy)
        a = np.arctan2(y-cy,x-cx)
        rays = np.sin(89*a+.14*r+np.sin(7*a))+.56*np.cos(131*a-.08*r)
        ring = np.exp(-((r-31+2*np.sin(13*a)+rays)/4)**2)
        fibres = (1+.23*rays)*np.exp(-((r-39)/17)**4)
        # Preserve the pupil and limbal ring. Reflections come from Metal.
        band = (r>19)&(r<55)
        color = atlas[:,:,:3].astype(float)
        color += fibres[:,:,None]*[25,30,23]+ring[:,:,None]*[25,14,4]
        atlas[band,:3] = np.clip(color[band],0,255)
    maps[4] = (edge,factors,atlas.tobytes())


def make(source, output):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.name = 'Rowan | AEGIS master'
    scene.unit_settings.system = 'METRIC'
    for i, name in enumerate(variants):
        path = source/(name+'.acl')
        joints, maps, parts = lib['decode'](path, 'F00')
        assert len(maps) == 9
        optical_material(maps)
        if not i:
            baseline = joints
            rig = lib['armature'](scene, 'Rowan', joints, 0)
            rig.hide_set(True)
        assert joints == baseline
        group = bpy.data.collections.new(name)
        group['source'] = hashlib.sha256(path.read_bytes()).hexdigest()
        scene.collection.children.link(group)
        mats = [lib['material'](name+' '+s,s,True,*m) for s,m in zip(lib['SLOTS'],maps)]
        for index, part in enumerate(parts):
            lib['add_part'](group,rig,mats,part)
            obj = group.objects[-1]
            obj['part'] = index
            slot,n,index_count = struct.unpack_from('<3I',part)
            if slot == 6 and n % 34 == 0 and index_count == n // 34 * 96:
                slot = 5
            points = np.array([v[:3] for v in struct.iter_unpack('<6f4B6f',part[12:12+52*n])])
            for label, delta in sculpt(points,joints,slot):
                if abs(delta).max() < 1e-6:
                    continue
                if not obj.data.shape_keys:
                    obj.shape_key_add(name='Basis')
                key = obj.shape_key_add(name=label, from_mix=False)
                dest = (points+delta)[:,[0,2,1]] * [.01,-.01,.01]
                key.data.foreach_set('co',np.ascontiguousarray(dest,dtype=np.float32).ravel())
                key.value = 1
        group.hide_render = group.hide_viewport = bool(i)
    lib['studio'](scene)
    scene.camera = bpy.data.objects['F00 portrait']
    scene.render.resolution_x,scene.render.resolution_y = 800,1120
    scene.camera.data.lens = 112
    for screen in bpy.data.screens:
        for area in screen.areas:
            if area.type == 'VIEW_3D':
                v = area.spaces.active
                v.overlay.show_overlays = False
                v.shading.color_type = 'TEXTURE'
                v.region_3d.view_location = (0,0,1.47)
                v.region_3d.view_rotation = (.70710678,.70710678,0,0)
                v.region_3d.view_distance = .68
    assert not output.exists()
    bpy.context.preferences.filepaths.file_preview_type = 'NONE'
    bpy.ops.wm.save_as_mainfile(filepath=str(output),compress=True)


def export(source, target):
    # Use a fresh background session. Read rest vertices with shape keys
    # evaluated and the armature in rest position; never bake a posed frame.
    rig = bpy.data.objects['Rowan']
    rig.data.pose_position = 'REST'
    assert len(rig.data.bones) == 27 and all(i.packed_file for i in bpy.data.images if i.source=='FILE')
    for name in variants:
        group = bpy.data.collections[name]
        group.hide_viewport = False
        bpy.context.view_layer.update()
        graph = bpy.context.evaluated_depsgraph_get()
        path = source/(name+'.acl')
        joints,maps,parts = lib['decode'](path,'F00')
        raw = path.read_bytes()
        assert hashlib.sha256(raw).hexdigest() == group['source']
        optical_material(maps)
        out = bytearray(raw[:336])
        for edge,factors,pixels in maps:
            out.extend(struct.pack('<I4f',edge,*factors))
            out.extend(pixels)
        objects = sorted(group.objects,key=lambda o:o['part'])
        assert len(objects)==len(parts)
        seams = {}
        for i,(obj,part) in enumerate(zip(objects,parts)):
            mesh = obj.evaluated_get(graph).data
            slot,n,indices = struct.unpack_from('<3I',part)
            if slot == 6 and n % 34 == 0 and indices == n // 34 * 96:
                slot = 5
            assert obj['part']==i and len(mesh.vertices)==n and len(mesh.polygons)*3==indices
            assert all(tuple(p.vertices)==t for p,t in zip(mesh.polygons,struct.iter_unpack('<3H',part[12+52*n:])))
            block = bytearray(part)
            pts = np.empty(3*n,np.float32)
            mesh.vertices.foreach_get('co',pts)
            pts = pts.reshape((-1,3))[:,[0,2,1]] * [100,100,-100]
            assert np.isfinite(pts).all()
            rows = np.ndarray((n,6),'<f4',buffer=block,offset=12,strides=(52,4))
            # Transport authored split normals with the local deformation.
            # Identity where no sculpt is applied, including hands and feet.
            if obj.data.shape_keys:
                base = rows[:,:3].astype(float)
                def move(q):
                    return q+sum(d*obj.data.shape_keys.key_blocks[k].value
                                 for k,d in sculpt(q,joints,slot) if k in obj.data.shape_keys.key_blocks)
                jac = np.stack([(move(base+v)-move(base-v))/.02 for v in np.eye(3)*.01],axis=-1)
                normals = np.einsum('nji,nj->ni',np.linalg.inv(jac),rows[:,3:])
                rows[:,3:] = normals/np.linalg.norm(normals,axis=1)[:,None]
                # Preserve exact rest bits on stationary seams. Blender scales
                # cm to metres and back, so untouched points can differ by ulps.
                expected = move(base)
                if np.max(abs(expected-pts)) > .0001:
                    raise ValueError('Only the authored master sliders may be baked')
                rows[:,:3] = np.where(abs(expected-base) < .00004,base,pts)
            elif np.max(abs(rows[:,:3]-pts)) > .0001:
                raise ValueError('Template vertex changed')
            if slot in (0,1,7):
                for index in range(n):
                    key = bytes(part[12+52*index:24+52*index])
                    point = seams.setdefault(key, rows[index,:3].copy())
                    if max(abs(point-rows[index,:3])) > .0001:
                        raise ValueError("Discontinuous skin")
                    rows[index,:3] = point
            out.extend(block)
        out.extend(hashlib.sha256(out).digest())
        assert len(out)==len(raw) and out!=raw
        with (target/(name+'.acl')).open('xb') as file:
            file.write(out)
        print(name,len(out),hashlib.sha256(out).hexdigest())


if __name__ == '__main__':
    if not bpy.app.background:
        raise ValueError('Background only')
    mode, source, output = sys.argv[sys.argv.index('--')+1:]
    {'make':make,'export':export}[mode](Path(source),Path(output))
