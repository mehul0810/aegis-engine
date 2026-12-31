"""Fit clothed adult presets to the pinned HM08 sources. Run with Blender, offline."""
from functools import lru_cache, partial
import hashlib
import json
import numpy as np
import math
from pathlib import Path
import re
import runpy
import struct
import subprocess
import sys
import zipfile

import bpy
from mathutils import Vector

house = runpy.run_path(str(Path(__file__).with_name("cook-house-models.py")))
portrait = runpy.run_path(str(Path(__file__).with_name("character-portrait.py")))
# height (cm, crown to sole), target mix, breadth, depth, leg share adjustment,
# jaw breadth, nose projection (cm), hair, outfit, complexion, eye, dye.
PRESETS = {
    "M00": (178,.70,1,1,0,1,0,"short02","02","A","brown",0),
    "F00": (166,.70,1,1,0,1,0,"bob02","01","A","brown",0),
    "M01": (185,.12,1.07,1.09,-.03,1.11,.32,"short03","03","C","grey",1),
    "F01": (158,.30,1.06,1.08,-.02,1.10,.18,"ponytail01","02","D","brown",1),
    "M02": (172,.55,.98,1.04,.01,.96,-.18,"afro01","04","D","brownlight",2),
    "F02": (175,.05,.94,.94,.04,.89,.30,"short01","01","C","green",2),
    "M03": (166,.96,1.03,1.07,-.04,1.06,-.23,"short01","05","B","brown",3),
    "F03": (162,.89,1.02,.98,-.03,1.05,-.24,"bob01","02","B","brown",3),
    "M04": (191,.26,.96,.94,.045,.91,.25,"short02","02","E","brown",4),
    "F04": (170,.54,1.10,1.14,.00,1.12,.10,"afro01","01","E","brown",4),
    "M05": (181,.48,1.12,1.18,-.01,1.12,.14,"short04","03","F","bluegreen",5),
    "F05": (155,.18,.97,1.06,-.01,.95,.32,"bob02","02","F","grey",5),
    "M06": (175,.04,.94,.97,.03,.90,.39,"short03","05","C","green",6),
    "F06": (180,.80,.97,.92,.045,.92,-.12,"ponytail01","01","A","brownlight",6),
    "M07": (188,.84,1.02,1.02,.02,1.07,-.12,"short01","04","A","brown",7),
    "F07": (164,.40,1.08,1.12,-.04,1.09,.24,"short03","02","D","brown",7),
    "M08": (169,.36,1.15,1.16,-.035,1.15,.12,"afro01","02","E","brown",8),
    "F08": (173,.09,1.02,1.04,.025,.97,.35,"bob01","01","C","bluegreen",8),
    "M09": (183,.64,.96,.92,.01,.94,-.06,"short02","05","B","brownlight",9),
    "F09": (160,.97,.95,.97,.02,.94,-.28,"bob02","02","B","brown",9),
    "M10": (177,.15,1.09,1.12,-.005,1.04,.21,"short04","04","F","grey",10),
    "F10": (168,.62,1.03,1.07,-.02,1.06,.07,"short01","01","F","green",10),
}
DYES = [(1,.93,.86),(.44,.62,1),(.93,.53,.40),(.47,.81,.71),(.64,.57,.81),
        (.95,.86,.62),(.46,.58,.65),(.92,.56,.54),(.58,.72,.49),(.85,.68,.46),(.46,.43,.45)]
CENTRE = ["pelvis","spine-3","spine-1","neck","head"]
SIDE = ["upper-leg","knee","ankle","shoulder","elbow","hand","eye","lid","smile","brow"]
JOINTS = CENTRE + [s+"-"+j for s in ("l","r") for j in SIDE] + ["l-lower", "r-lower"]


def smooth(a, b, x):
    u = max(0, min(1, (x-a)/(b-a)))
    return u*u*(3-2*u)


def landmarks(text, points):
    groups = {}
    for chunk in text.split("\ng joint-")[1:]:
        name = chunk.split()[0]
        if name in JOINTS or name[2:].startswith('finger-'):
            indices = sorted({int(k.split('/')[0])-1 for line in chunk.split('\ng ')[0].splitlines()
                              if line.startswith('f ') for k in line.split()[1:]})
            groups[name] = sum((points[i] for i in indices), Vector())/len(indices)
    return groups


def relax_hands(points, landmarks):
    # Fit a relaxed rest shape to each palm's own axes. Bend the fingers
    # along a circular arc beyond the knuckles, leaving the thumb free.
    for side, sign in [('l-', 1), ('r-', -1)]:
        root = landmarks[side+'finger-3-1']
        across = (landmarks[side+'finger-2-1']-landmarks[side+'finger-5-1']).normalized()
        digit = landmarks[side+'finger-3-4']-root
        normal = digit.cross(across).normalized()*sign
        axis = across.cross(normal)*sign
        for p in points:
            offset = p-root
            if offset.length_squared > (digit.length*1.6)**2:
                continue
            distance = offset.dot(axis)
            depth = offset.dot(normal)
            if distance <= 0 or depth > .38:
                continue
            span = offset.dot(across)
            t = distance/digit.length
            radius = digit.length/(.73-.16*max(-1,min(1,span/.35)))
            angle = distance/radius
            arc = (radius-depth)*math.sin(angle)-distance
            roll = (radius-depth)*(1-math.cos(angle))
            p += (axis*arc+normal*roll-across*(span*.22*smooth(0,1,t)))*smooth(.38,.17,depth)


def mask(text):
    indices = set()
    for low, high in re.findall(r'(\d+)(?:\s*-\s*(\d+))?', text):
        indices.update(range(int(low), int(high or low)+1))
    return indices


def accessory(archive, points, group, name):
    key = f'{group}/{name}/{name}'
    binding, _, hidden = archive.read(key+'.mhclo').decode().partition('delete_verts')
    fitted = house['fitted'](binding, points)
    original, faces = house['geometry'](archive.read(key+'.obj').decode())
    if len(fitted) != len(original):
        raise ValueError('Incomplete fitting '+name)
    return fitted, faces, mask(hidden)


def atlas(archive, key, size, crop=False):
    cmd = ['ffmpeg','-nostdin','-v','error','-threads','1','-i','pipe:0','-vf',
           ('crop=iw*0.32:ih*0.5:iw*0.68:ih*0.25,' if crop else '') +
           f'scale={size}:{size}:flags=area+accurate_rnd+bitexact',
           '-frames:v','1','-pix_fmt','rgba','-f','rawvideo','pipe:1']
    data = subprocess.run(cmd, input=archive.read(key), stdout=subprocess.PIPE, timeout=30, check=True).stdout
    if len(data) != size*size*4:
        raise ValueError(key)
    return data


def complexion(data, code):
    # Fixed HM08 facial UV island. Modulate pigment, not highlights, so
    # small detail stays attached during a blink or turn.
    image = np.frombuffer(data,dtype=np.uint8).reshape(1024,1024,4).copy()
    x,y = np.mgrid[0:1024,0:1024].astype(np.float32)
    u,v = y*(192/1024), abs(x*0.25-136.5)
    def patch(cx,cy,sx,sy):
        return np.exp(-((u-cx)/sx)**2-((v-cy)/sy)**2)
    seed = int(code[1:])+20*(code[0]=='F')
    rng = np.random.default_rng(seed)
    noise = rng.normal(size=u.shape).astype(np.float32)
    cheek = patch(113,26,12,12)
    lip = patch(137,0,5.3,10)
    lid = patch(91,20,2,8) + patch(100,19,2.1,9)
    fold = patch(129,9+.32*(u-122),9,1.9)
    grain = noise*2.7*patch(111,0,56,49)
    beard = patch(151,21,21,21)+.75*patch(130,6,4,10)
    if code[0]=='M':
        grain -= np.maximum(0,beard-lip)*(11+6*(seed%4)+noise*5)
    elif seed%3==1:
        grain -= 22*cheek*(noise>1.7)
    relief = grain - 12*lid - 13*fold - 17*patch(121,4,2,5)
    for channel,rose in enumerate([5,-5,-4]):
        rgb = image[:,:,channel].astype(np.float32)
        image[:,:,channel] = np.clip(rgb+(relief+rose*(cheek+lip*1.4))*np.minimum(1,rgb/112),0,255)
    return image.tobytes()


def knit(data, code, dye, *, fitted=False):
    # Author a plain knit on the shirt islands of the four matching
    # two-piece outfits. Leave denim, fasteners and footwear independent.
    palettes = [
        (53,79,104),(126,67,51),(35,97,87),(191,163,126),(53,57,68),
        (119,57,70),(127,146,153),(139,104,41),(70,88,56),(85,58,97),(157,158,142)]
    fabric = np.frombuffer(data,dtype=np.uint8).reshape(1024,1024,4).copy()
    row,col = np.mgrid[0:1024,0:1024].astype(np.float32)
    y,x = row/1024,col/1024
    female = code[0]=='F'
    if female:
        upper = (y<.413) | ((x>.701)&(y>.51))
        cx,cy,r = .792,.23,.081
    else:
        upper = (y<.405) | (x>.764)
        cx,cy,r = .558,.17,.072
    radius2 = (x-cx)**2 + (y-cy)**2
    patch = radius2 < r*r
    cloth = fabric[:,:,:3].astype(np.float32)
    red,green,blue = cloth.transpose(2,0,1)
    grain = np.random.default_rng(1024+dye).normal(0,3,size=x.shape)
    weave = grain+2*np.sin(2.35*col)*np.cos(1.74*row)
    brightness = np.clip(blue/132,.34,1.35)
    brightness[patch] = 1
    trim = (red>blue*1.35)&(red>130)&~patch
    brightness[trim] = .72
    if fitted:
        # Match the surrounding knit across the masked chest island. A
        # constant white fill leaves a circular rim under grazing light.
        radius = np.sqrt(radius2) / r
        ring = (radius >= 1.04) & (radius <= 1.16) & ~trim
        fill = np.median(brightness[ring])
        t = np.clip((radius-1) / .22, 0, 1)
        brightness = fill + (brightness-fill)*t*t*(3-2*t)
    tint = palettes[(dye+4*int(female))%len(palettes)]
    for c,value in enumerate(tint):
        layer = np.clip(brightness*value+weave,0,255)
        fabric[:,:,c][upper] = layer[upper]
    return fabric.tobytes()


def weights(p, kind, joints, detailed=False, *, fit_lids=False):
    x, y, z = p
    left = x >= 0
    x = abs(x)
    base = 5 if left else 15
    hip, knee, ankle, shoulder, elbow, hand, eye, lid, smile, brow = joints[base:base+10]
    def blend(a, b, t):
        return {a: 1-t, b: t}
    if kind == 'eyes':
        return {base+6: 1}
    if kind == 'hair':
        return {4: 1}
    if kind == 'brow':
        return {base+9: 1}
    if kind == 'shoe':
        return blend(base+1,base+2,smooth(ankle.y+6,ankle.y-3,y))
    if y > joints[3].y:
        # Weight eyelids around the aperture. Separate eyeballs never inherit closure.
        dx = abs(x-abs(eye.x))
        front = smooth(eye.z-.5,eye.z+.65,z)
        # Two translating controls close the aperture without flattening
        # the lid normals with a singular scale matrix.
        dy = y-lid.y
        # Each control travels one centimetre. For the close-up fits,
        # allow a slight overlap to seal the corners at full closure.
        travel = 1.001 if detailed else .995
        # Keep the outside corner inside the closure weights on a wider
        # fitted orbit. Apply the same rule to skin, tear line and lashes.
        reach = min(1.21, max(1., abs(eye.x)/3.02)) if fit_lids else 1.
        blink = front*smooth(2.05,1.32,dx/reach)*smooth(1.64,.79,abs(y-eye.y))*min(1,abs(dy)*travel)
        if detailed:
            # Keep closure on the lid. The original upper support extends
            # into the inner brow and pulls it down during a blink.
            blink *= smooth(.83,.54,y-eye.y)
        if fit_lids:
            # The lower lash line ends approximately 7 mm below the pivot.
            # Taper before the cheek, or a blink drags recessed cheek skin
            # up into the globe instead of sliding the lid over its surface.
            blink *= smooth(1.1,.70,eye.y-y)
        control = base+7 if dy>=0 else (25 if left else 26)
        grin = front*math.exp(-((x-2.35)/1.48)**2 - ((y-smile.y)/1.9)**2)
        lift = front*smooth(3,1.4,dx)*smooth(1.5,.45,abs(y-brow.y))
        head = smooth(joints[3].y,joints[4].y-1,y)
        return {4: head*(1-max(blink,grin,lift)),3:1-head,control:blink,base+8:grin,base+9:lift}
    if y > hip.y-8 and x > abs(shoulder.x)-6:
        # Split sleeves from the rib cage by the shoulder-to-elbow axis.
        arm = smooth(-5,4,x-abs(shoulder.x)+min(0,y-shoulder.y)*.38)
        arm *= smooth(hip.y-8,hip.y+2,y) if x < abs(shoulder.x)+12 else 1
        t = (p-elbow).dot((hand-shoulder).normalized())
        wrist = smooth(-4,3,(p-hand).dot((hand-elbow).normalized()))
        if arm > 0:
            return {2:1-arm,base+3:arm*(1-smooth(-6,6,t)),
                    base+4:arm*(smooth(-6,6,t)-wrist),base+5:arm*wrist}
    if y > shoulder.y:
        return blend(2,3,smooth(shoulder.y+2,joints[3].y,y))
    if y > joints[1].y:
        return blend(1,2,smooth(joints[1].y,joints[2].y,y))
    if y > hip.y+5:
        return blend(0,1,smooth(hip.y+5,joints[1].y,y))
    if y > knee.y+8:
        # The trouser yoke spans both thighs. Fade to the leg on its
        # own side below the crotch instead of tearing the centre seam.
        share = smooth(hip.y+5,hip.y-15,y)
        middle = .5*smooth(6,0,x)*smooth(hip.y-28,hip.y-12,y)
        return {0:1-share,base:share*(1-middle),20-base:share*middle}
    if y > ankle.y+6:
        return blend(base,base+1,smooth(knee.y+8,knee.y-8,y))
    return blend(base+1,base+2,smooth(ankle.y+6,ankle.y-3,y))


def chunks(kind, coords, faces, joints, face=False, detail_slot=None, fit_code=None, nails=None, adjust=None,
           influences=weights, *, restyle=False):
    # Compute normals before partitioning so material and index seams do not
    # split the shading. Positions and bind translations are in centimetres.
    obj = house['component'](kind, coords, faces, 100000)
    mesh = obj.data
    # Both UV charts use this geometry. Split them only after subdivision
    # so the mouth and eye seams retain their normals and influences.
    if restyle and detail_slot in (0,1):
        portrait['refine_expression'](mesh,joints)
    if detail_slot == 5:
        portrait['soften_cut'](mesh,joints[11])
    if detail_slot == 7:
        portrait['round_tips'](mesh,coords)
    if adjust:
        # Keep the original joint influences across the seam correction.
        rest = [Vector((v.co.x, v.co.z, -v.co.y)) for v in mesh.vertices]
        adjust(mesh)
    verts, indices = {}, []
    cache = {}
    for tri in mesh.loop_triangles:
        if tri.area <= .000006:
            continue
        corners = [(mesh.loops[i].vertex_index, *mesh.uv_layers.active.data[i].uv) for i in tri.loops]
        if kind == 'skin':
            if face != all(.68 <= u <= 1 and .25 <= v <= .75 for _,u,v in corners):
                continue
            if detail_slot is not None and (detail_slot == 7) != all(
                    portrait['is_hand'](u,v,mesh.vertices[i].co.x) for i,u,v in corners):
                continue
        if detail_slot == 7:
            corners = portrait['distal_uv'](corners,nails)
        if len(verts)+3 > 4096 or len(indices)+3 > 12288:
            yield verts, indices
            verts, indices = {}, []
        for key in corners:
            i,u,v = key
            if key not in verts:
                if face:
                    u,v = (u-.68)/.32,(v-.25)*2
                if i not in cache:
                    vert = mesh.vertices[i]
                    x,z,y = vert.normal
                    n = Vector((x,y,-z)).normalized()
                    # BMesh compacts indices after removing hidden vertices.
                    a,c,b = vert.co
                    point = Vector((a,b,-c))
                    if kind == 'skin':
                        # A translating lid retains its bind normals. Soften
                        # the inward-facing rim to avoid a bright grazing
                        # highlight from the folded surface on a closed eye.
                        # Use the same normals on both sides of the UV split.
                        eye = joints[11 if a > 0 else 21]
                        lid = smooth(2.2,1.35,abs(a-eye.x))*smooth(1.5,.66,abs(b-eye.y))
                        lid *= smooth(-.42,.48,point.z-eye.z)
                        n = n.lerp(Vector((-.12 if a > 0 else .12,0,1)),(.64 if detail_slot is not None else .88)*lid).normalized()
                    if detail_slot in (0,1):
                        # Keep the recessed side of the lip seam out of
                        # the rim light. The two fits have different jaw lengths.
                        mid = eye.y - (7.67 if fit_code.startswith('M') else 6.74)
                        cavity = smooth(.42,.16,abs(b-mid))*smooth(2.76,2.38,point.z-eye.z)
                        cavity *= smooth(-1,1,point.z-eye.z)*smooth(2.60,1.9,abs(a))
                        n = n.lerp(Vector((0,0,1)),.96*cavity).normalized()
                    if detail_slot == 4:
                        # The iris in this mesh is recessed. Reconstruct the
                        # outer corneal normal over the fitted ocular centre.
                        eye = joints[11 if a > 0 else 21]
                        n = (point - eye + Vector((0,.352 if fit_code.startswith('M') else .27,.035))).normalized()
                    row = influences(rest[i] if adjust else point,kind,joints,detail_slot is not None)
                    pairs = [(k,w) for k,w in row.items() if w > .00001]
                    pairs += [(0,0)]*(4-len(pairs))
                    ids, values = zip(*pairs)
                    unit = sum(values)
                    cache[i] = (*point, *n, *ids, *(w/unit for w in values))
                data = struct.pack('<6f4B6f',*cache[i],max(0,min(1,u)),max(0,min(1,1-v)))
                verts[key] = len(verts),data
            indices.append(verts[key][0])
    if detail_slot == 0:
        rim,triangles = portrait['wet_rim'](coords,joints,influences)
        start = len(verts)
        if start+len(rim)>4096 or len(indices)+len(triangles)>12288:
            raise ValueError('No space for wet margin')
        verts.update({('rim',i):(start+i,data) for i,data in enumerate(rim)})
        indices.extend(start+i for i in triangles)
    if verts:
        yield verts, indices
    bpy.data.objects.remove(obj,do_unlink=True)
    bpy.data.meshes.remove(mesh)


def build(code, root, archive, texture, detailed=False, *, preset=None, wardrobe=None, restyle=False):
    height,mix,width,depth,legs,jaw,nose,hair,suit,skin,eye,dye = preset or PRESETS[code]
    who = 'male' if code[0]=='M' else 'female'
    text = (root/'base.obj').read_text()
    points, faces = house['geometry'](text,'body')
    for morph, weight in [('asian',mix),('caucasian',1-mix)]:
        for line in (root/f'{morph}-{who}-young.target').read_text().splitlines():
            if line and not line.startswith('#'):
                i,*delta = line.split()
                points[int(i)] += Vector(tuple(map(float,delta)))*weight
    rest = landmarks(text, points)
    # A variable cast adds its own control ranges. Leave room for the
    # generated jaw and nose instead of stacking them on the full fixed
    # actor exaggeration. The original fixed wardrobe is unchanged.
    if restyle:
        jaw = 1 + .36*(jaw-1)
        nose *= .35
    # Morph the attachment helpers along with the body, before fitting garments.
    eye_y, hip = rest['l-eye'].y, rest['pelvis'].y
    for p in points:
        x,y,z = p
        head = smooth(rest['neck'].y,eye_y-.35,y)
        mandible = math.exp(-((y-eye_y+.78)/.48)**2)
        p.x *= 1+(width-1)*(1-head*.62)+(jaw-1)*mandible*head
        p.y += legs*min(0,y-hip)
        p.z *= 1+(depth-1)*(1-.8*head)
        # Separate eye spacing, cheek breadth and the width of the nose.
        variation = int(code[1:])
        xx = abs(x)
        orbit = math.exp(-((xx-.3)/.29)**2-((y-eye_y)/.37)**2)
        cheek = math.exp(-((xx-.49)/.27)**2-((y-eye_y+.32)/.26)**2)
        if wardrobe:
            # Apply the same smooth asymmetry to helper points before fitting
            # accessories. HM08 coordinates are decimetres before stature fit.
            fullness, asymmetry = wardrobe['CHEEKS'][code]
            p.z += .01*(fullness+asymmetry*math.tanh(x*5))*cheek*head*smooth(.1,.8,z)
        nose_tip = math.exp(-(xx/.19)**2-((y-eye_y+.36)/.19)**2)
        p.x *= 1 + head*(.048*math.sin(variation*2)*orbit + (.074 if restyle else .14)*math.sin(variation)*nose_tip)
        p.z += .043*math.sin(variation*3.7)*cheek*head
        p.z += .1*nose*math.exp(-(x/.16)**2-((y-eye_y+.38)/.29)**2)*smooth(.85,1.5,z)
    joints = landmarks(text,points)
    relax_hands(points,joints)
    if detailed:
        # The fitted joint helper cubes move along with the fingers.
        joints = landmarks(text,points)
    outfit = who+'_casualsuit'+suit
    garments, fabric, covered = accessory(archive,points,'clothes',outfit)
    shoes, leather, bare = accessory(archive,points,'clothes','shoes02')
    # Use a closed crown instead of layered transparent afro cards on
    # this opaque path. Preserve the different rounded silhouette.
    style = 'short04' if hair=='afro01' else hair
    hair_points, locks, _ = accessory(archive,points,'hair',style)
    eyebrows, brows, _ = accessory(archive,points,'eyebrows','eyebrow005')
    eyes, irises, _ = accessory(archive,points,'eyes','high-poly')
    # The high-poly eyes include a second transparent cornea in an
    # isolated UV island. Opaque draws use the iris and AEGIS clearcoat.
    irises = [f for f in irises if not all(u>.86 and v<.14 for _,(u,v) in f)]
    floor = min(p.y for p in shoes)
    scale = height/(max(points[i].y for face in faces for i,_ in face)-floor)
    # Seat the opaque eye surface 1.3 mm inside the fitted orbit. Without
    # this clearance the iris cuts through the lower lid on wider faces.
    for p in eyes:
        p.z -= .13/scale
        if detailed and not restyle and code.startswith('M'):
            # The fitted iris centres diverge in this base. Align each
            # globe to its optical axis before the shared gaze animation.
            pivot = joints['l-eye' if p.x>0 else 'r-eye']
            a = -.050 if p.x>0 else .050
            local = p-pivot
            p.x = pivot.x+local.x*math.cos(a)+local.z*math.sin(a)
            p.z = pivot.z-local.x*math.sin(a)+local.z*math.cos(a)
    if restyle:
        portrait['straighten_eyes'](eyes,irises,joints)
        portrait['seat_eyes'](points,eyes,joints,scale)
    def fit(p):
        return (p-Vector((0,floor,0)))*scale
    # Sweep bangs around the temple. Clear both brows and the scalp.
    for p in hair_points:
        e = joints['l-eye']
        h = (p.y-e.y)*scale
        z = (p.z-e.z)*scale
        if hair == 'afro01':
            cap = smooth(-1,5,h)
            p.y += cap*(1.1+.18*math.sin(31*p.x)*math.sin(29*p.z))/scale
            p.x *= 1+cap*.095
            p.z += cap*.6/scale
        if hair=='short03':
            p.y += 2.9*smooth(-1,1,z)*smooth(6,0,h)/scale
        if style=='short02':
            # Clear the neck immediately behind the ears.
            p.x *= 1+.035*smooth(-2,-5,h)*smooth(-6,-10,z)
        if hair=='bob01':
            a = .86*smooth(8,-1,h)*smooth(-2,1,z)*smooth(6,1,p.x*scale)
            c,s = math.cos(a),math.sin(a)
            origin = e.z-7/scale
            p.x,p.z = p.x*c-(p.z-origin)*s,origin+p.x*s+(p.z-origin)*c
        if hair=='bob02':
            a = .54*smooth(7,-2,h)*smooth(-13,-4,h)*smooth(-3.5,.8,z)*smooth(4,1,p.x*scale)
            c,s = math.cos(a),math.sin(a)
            origin = e.z-8.5/scale
            p.x,p.z = p.x*c-(p.z-origin)*s,origin+p.x*s+(p.z-origin)*c
        if hair.startswith('short'):
            front = smooth(-5,-1,z)*smooth(-3,0,h)
            p.z += .40*front/scale
            p.x *= 1+.03*front
        if style=='short04':
            # The opaque cut otherwise spans the ear and the cheek.
            sideburn = smooth(2,-2,h)*smooth(-11,-7,z)
            p.x *= 1-.20*sideburn
    for p in eyebrows:
        p.y += .032*math.exp(-((abs(p.x)*scale-1.3)/1.9)**2)
        p.z += .003
    if detailed:
        # Follow the curvature over the optical surface. Keep the inner
        # rim and the helper joints intact through the closing motion.
        for i in {i for f in faces for i,_ in f}:
            p = points[i]
            pivot = joints['l-eye' if p.x>0 else 'r-eye']
            x,y,z = (p-pivot)*scale
            lid = smooth(1.80,.70,abs(x))*smooth(-.74,-.10,y)*smooth(1.35,.48,y)
            excess = max(0,z-(1.52 if code.startswith('M') else 1.47))
            p.z -= lid*min(.38,.60*excess)/scale
        # Sculpt the crease just above each lash line in bind space.
        # Preserve the rim itself, the optical clearance and the rig.
        for index in (95,94,93,90,89,91,92,82):
            for i in (index,index+6784):
                points[i].z -= (.035 if index in (95,82) else .081)/scale
    # Lift the shoulder seams off the skin after fitting. Preserve the
    # original height of the sock shafts where the outfit has shorts.
    for p in garments:
        shoulder = joints['l-shoulder' if p.x>0 else 'r-shoulder']
        p.y += .042*smooth(.75,1.35,abs(p.x))*smooth(.0,.55,p.y-shoulder.y)
    shorts = who=='female' and suit=='02'
    # Tuck the boot shaft inside the trouser cuff.
    for p in shoes:
        ankle = joints['l-ankle' if p.x>0 else 'r-ankle']
        taper = 0 if shorts else .40*smooth(0,6,(p.y-ankle.y)*scale)
        p.x += (ankle.x-p.x)*taper
        p.z += (ankle.z-p.z)*taper
    joints = {j:fit(p) for j,p in joints.items()}
    for side in ['l','r']:
        e = joints[side+'-eye']
        joints[side+'-lid'] = e+Vector((0,-.27,1.4))
        joints[side+'-lower'] = e+Vector((0,-.52,1.4))
        joints[side+'-smile'] = e+Vector((0,-7.1,1.5))
        joints[side+'-brow'] = e+Vector((0,2.15,1.5))
    rig = [joints[j] for j in JOINTS]
    hidden = covered | bare
    if who == 'female':
        # Extend the garment mask under both fitted crew necks. The source
        # mask alone exposes the clavicle through the shirt on an arm swing.
        neck_y = joints['neck'].y
        for i,p in enumerate(points):
            if abs(p.x)*scale > 6.9 and neck_y-11 < (p.y-floor)*scale < neck_y+2:
                hidden.add(i)
    exposed = [f for f in faces if not all(i in hidden for i,_ in f)]
    # Remove unused atlas islands. Keep only pixels addressed by a visible
    # triangle, with a bilinear guard band. Never ship the raw source atlas.
    age = 'middleage' if skin in 'BEF' else 'young'
    region = {'A':'asian','B':'asian','C':'caucasian','D':'african','E':'african','F':'caucasian'}[skin]
    variant = 'dark' if region=='african' else 'light'
    suffix = ('3' if age=='young' else '2') if region=='asian' else ''
    skin_map = f'skins/{age}_{region}_{who}/{age}_{variant}skinned_{who}_diffuse{suffix}.png'
    hair_map = style
    pigment = [(0.40,.31,.24),(.31,.21,.16),(.6,.41,.24),(.21,.18,.16),
               (.32,.25,.22),(.96,.82,.68),(.53,.31,.21),(.32,.19,.10),(.73,.65,.55),
               (.18,.14,.12),(.77,.57,.33)][dye]
    groups = [
        ('skin',points,exposed,skin_map,1024,(1,.96,.93),.63,True),
        ('skin',points,exposed,skin_map,512,(1,.96,.93),.54,False),
        ('fabric',garments,fabric,f'clothes/{outfit}/{outfit}_diffuse.png',1024,DYES[dye],.78,False),
        ('shoe',shoes,leather,'clothes/shoes02/shoes02_diffuse.png',512,(.61,.55,.52),.56,False),
        ('eyes',eyes,irises,'eyes/materials/'+eye+'_eye.png',256,(1,1,1),.22,False),
        ('hair',hair_points,locks,f'hair/{style}/{hair_map}_diffuse.png',512,pigment,.67,False),
        ('brow',eyebrows,brows,None,0,tuple(.17*v for v in pigment),.72,False)]
    materials, parts = [], []
    correction = {}
    nails = None
    if detailed:
        groups[4] = ('eyes',eyes,irises,'eyes/materials/'+eye+'_eye.png',512,(.91,.91,.89),.54,False)
        shade = (.122,.073,.052) if who=='female' else (.38,.31,.28)
        groups[5] = ('hair',hair_points,locks,f'hair/{style}/{hair_map}_diffuse.png',1024,shade,.80,False)
        groups[6] = ('brow',eyebrows,brows,'eyebrows/eyebrow005/eyebrow005.png',512,(1,.85,.73),.72,False)
        groups.append(('skin',points,exposed,None,1024,(1,.96,.93),.57,False))
        body_cm = list(map(fit,points))
        nails = portrait['nail_charts'](exposed)
        charts = portrait['fields'](body_cm,exposed,joints,list(map(fit,hair_points)),locks, fixed_hair=not restyle)
    casual = who=='female' or suit in ('02','04')
    # The hand islands need to participate in sleeve fitting before fabric
    # is emitted. Preserve the original on-disk material and mesh order.
    pending = list(range(len(groups)))
    if wardrobe and detailed:
        pending.insert(2, pending.pop(7))
    materials = [None] * len(groups)
    influences = partial(weights, fit_lids=restyle)
    facial_parts = []
    for slot in pending:
        kind,coords,polys,key,size,color,rough,face = groups[slot]
        image = texture(key,size,face) if key else b''
        if kind=='fabric' and casual:
            image = knit(image,code,dye,fitted=wardrobe is not None)
            color = (1,1,1)
        if kind=='skin':
            if face:
                image = complexion(image,code)
            if detailed and slot==7:
                raw = np.frombuffer(texture(skin_map,2048,False),np.uint8).reshape(2048,2048,4)
                image = raw[1024:,640:1664].copy().tobytes()
                polys_on_map = [[(i,portrait['local_uv'](7,u,v)) for i,(u,v) in f]
                                for f in polys if all(portrait['is_hand'](u,v,body_cm[i].x) for i,(u,v) in f)]
            else:
                polys_on_map = polys
            if detailed:
                if slot in charts:
                    image = portrait['skin'](image,charts[slot],code,slot)
                else:
                    image = portrait['body_skin'](image)
            image = crop_visible(image,size,polys_on_map,face)
            if detailed and slot==0:
                image = portrait['wet_map'](image)
            if detailed and slot==7:
                image = portrait['nail_detail'](image,nails,who=='female')
        if detailed and kind=='brow':
            image = portrait['brows'](image,who=='female',restyle=restyle)
        if detailed and kind=='hair':
            image = portrait['hair'](image,who=='female')
        if kind=='eyes' and detailed:
            image = portrait['eyes'](image)
        materials[slot] = struct.pack('<I4f',size,*color,rough)+image
        if restyle and kind == 'brow':
            # The fitted brow hairs use this atlas below. Its original
            # textured plane floats above the outer arch as the face
            # moves, leaving a second broken outline under the strands.
            continue
        adjust = None
        if wardrobe and kind == 'fabric':
            def adjust(mesh):
                skin = [struct.pack('<I', 1)+p[4:] if p[:4] == struct.pack('<I', 7) else p for p in parts]
                correction.update(wardrobe['correct'](mesh, skin, rig, who == 'female', moving=restyle))
        for verts,indices in chunks(kind,list(map(fit,coords)),polys,rig,face,slot if detailed else None,
                                    code,nails,adjust,influences,restyle=restyle):
            if restyle and slot in (0, 5):
                portrait['split_wedges'](verts, indices)
            if restyle and slot == 0:
                facial_parts.append((verts, indices))
            parts.append(struct.pack('<3I',slot,len(verts),len(indices))+
                         b''.join(value[1] for value in verts.values())+struct.pack('<%dH'%len(indices),*indices))
    if wardrobe and detailed:
        parts.sort(key=lambda p: struct.unpack_from('<I', p)[0])
    if detailed:
        materials.append(struct.pack('<I4f',0,.012,.008,.006,.92))
        surface = portrait['attachment_surface'](facial_parts) if restyle else None
        parts.extend(portrait['groom'](list(map(fit,hair_points)),locks,rig,who=='female',body_cm,exposed,influences,
                                      surface=surface))
        parts.append(portrait['lashes'](body_cm,rig,influences,who=='female',surface=surface))
    if not 7 <= len(parts) <= 24:
        raise ValueError('Unexpected mesh count')
    body = struct.pack('<4s3sBf',b'ACL3' if detailed else b'ACL2',code.encode(),len(parts),height)
    body += b''.join(struct.pack('<3f',*p) for p in rig)+b''.join(materials+parts)
    if len(body)+32 > 32<<20:
        raise ValueError('Oversized character')
    fit = wardrobe['inspect'](parts, code, height, rig, detailed) if wardrobe else None
    if wardrobe:
        fit['correction'] = correction
    return body+hashlib.sha256(body).digest(),rig,fit


def crop_visible(data,size,polys,face):
    out = bytearray(len(data))
    for f in polys:
        uv = [coord for _,coord in f]
        if face and not any(.68 <= u <= 1 and .25 <= v <= .75 for u,v in uv):
            continue
        if face:
            uv = [((u-.68)/.32,(v-.25)*2) for u,v in uv]
        xs,ys = zip(*uv)
        low,high = max(0,int(min(xs)*size)-4),min(size,int(max(xs)*size)+5)
        for y in range(max(0,int((1-max(ys))*size)-4),min(size,int((1-min(ys))*size)+5)):
            span = slice((y*size+low)*4,(y*size+high)*4)
            out[span] = data[span]
    return out


def main():
    root,destination,*selection = sys.argv[sys.argv.index('--')+1:]
    root,destination = Path(root),Path(destination)
    wardrobe = None
    detailed = selection[:1] == ['--detail']
    if detailed:
        selection = selection[1:]
    restyle = detailed and selection == ['--wardrobe', '--restyle']
    if restyle:
        selection = selection[:-1]
    if selection[:1] == ['--wardrobe']:
        if len(selection) != 1:
            raise ValueError('Wardrobe requires the fixed three-person catalog')
        wardrobe = runpy.run_path(str(Path(__file__).with_name('character-wardrobe.py')))
        selection = list(wardrobe['ALTERNATES'])
    elif detailed:
        selection = selection or ['M00','F00']
        if not set(selection) <= {'M00','F00'}:
            raise ValueError('The close-up fit supports M00 and F00')
    if not selection:
        selection = list(PRESETS)
    if not set(selection)<=PRESETS.keys() or len(selection)!=len(set(selection)):
        raise ValueError('Use unique IDs M00...M10 or F00...F10')
    for name,digest in house['PINS'].items():
        if '/' in name:
            continue
        path = root/name
        if path.stat().st_size > (300000000 if name=='system.zip' else 2000000):
            raise ValueError(name)
        with path.open('rb') as f:
            if hashlib.file_digest(f,'sha256').hexdigest()!=digest:
                raise ValueError('Unrecognized source '+name)
    destination.mkdir()
    result = {}
    with zipfile.ZipFile(root/'system.zip') as archive:
        @lru_cache(maxsize=24)
        def texture(key,size,face):
            return atlas(archive,key,size,face)
        for code in selection:
            preset = PRESETS[code]
            variants = wardrobe['pair'](code, preset) if wardrobe else [(code, preset)]
            for name,variant in variants:
                data,rig,fit = build(code,root,archive,texture,detailed,preset=variant,wardrobe=wardrobe,restyle=restyle)
                sha = hashlib.sha256(data).hexdigest()
                entry = dict(sha256=sha,preset=variant,parts=data[7],
                             landmarksCM=dict(zip(JOINTS,[list(v) for v in rig])))
                if restyle:
                    entry['fixedHairOcclusion'] = False
                if wardrobe:
                    entry.update(actor=code,fit=fit)
                    if name != code:
                        wardrobe['validate_pair'](result[code], entry)
                (destination/(name+'.acl')).write_bytes(data)
                result[name] = entry
                print(name,len(data),sha,flush=True)
    (destination/'catalog.json').write_text(json.dumps(result,indent=2)+'\n')


if __name__ == '__main__':
    main()
