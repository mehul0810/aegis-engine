"""Close-range materials for the two fitted HM08 adults. Called by the Blender cook."""
import math
import random
import struct

import bmesh
import numpy as np
from mathutils import Vector
from mathutils.bvhtree import BVHTree

# HM08 chart coordinates. Reuse the full-resolution wrist and digit islands.
def is_hand(u, v, x_cm):
    return abs(x_cm) > 30 and .35 <= u <= .78 and v < .208


def local_uv(slot, u, v):
    if slot == 0:
        return (u-.68)/.32, (v-.25)*2
    if slot == 7:
        return (u-.3125)*2, v*2
    return u, v


def paint(atlas, triangle, values):
    """Interpolate small per-vertex material fields over a UV triangle."""
    x, y = triangle[0]
    a, b = triangle[1][0]-x, triangle[1][1]-y
    c, d = triangle[2][0]-x, triangle[2][1]-y
    area = a*d-b*c
    if abs(area) < 1e-5:
        return
    w = atlas.shape[0]
    xs, ys = zip(*triangle)
    x0, x1 = max(0,math.floor(min(xs))), min(w,math.ceil(max(xs))+1)
    y0, y1 = max(0,math.floor(min(ys))), min(w,math.ceil(max(ys))+1)
    if x0 >= x1 or y0 >= y1:
        return
    dy = np.arange(y0,y1,dtype=np.float32)[:,None]+.5-y
    dx = np.arange(x0,x1,dtype=np.float32)[None,:]+.5-x
    u, v = (dx*d-dy*c)/area, (dy*a-dx*b)/area
    valid = (u>=-.002)&(v>=-.002)&(u+v<=1.002)
    s, t, r = values
    atlas[y0:y1,x0:x1][valid] = s + u[valid,None]*(t-s) + v[valid,None]*(r-s)


def smooth(field, passes=1):
    for _ in range(passes):
        for axis in (0,1):
            field = (np.roll(field,-1,axis)+2*field+np.roll(field,1,axis))*.25
    return field


# The central vertices are ordered from free edge towards cuticle.
PLATES = tuple(tuple(i+offset for i in group) for offset in (0,6668) for group in (
    (2777,2776),(2980,2079,2078,2824),(3019,2271,2270,2863),
    (3058,2463,2462,2902),(3097,2655,2654,2941)))
NAILS = frozenset(i for group in PLATES for i in group)


def nail_charts(polygons):
    """Reuse the empty top of the hand atlas for ten enlarged distal islands."""
    charts = []
    for index,group in enumerate(PLATES):
        uv = {i:((u-.3125)*2048,(1-2*v)*1024) for f in polygons
              if any(i in group for i,_ in f) for i,(u,v) in f}
        perimeter = np.array([xy for i,xy in uv.items() if i not in group])
        centre = perimeter.mean(axis=0)
        tip = np.subtract(uv[group[0]],uv[group[-1]])
        tip /= np.linalg.norm(tip)
        across = np.array((-tip[1],tip[0]))
        tile = np.array((104+204*(index%5),120+240*(index//5)))
        charts.append((centre,tile,perimeter,tip,across))
    return charts


def distal_uv(corners, charts):
    # Remap whole triangles after subdivision. Give the whole inset plate
    # and a band of skin the same transform, including the chart border.
    texels = [(i,(u-.3125)*2048,(1-2*v)*1024) for i,u,v in corners]
    for (cx,cy),(tx,ty),_,_,_ in charts:
        if all(abs(x-cx)<15 and abs(y-cy)<17 for _,x,y in texels):
            return [(i,(tx+6*(x-cx))/1024,1-(ty+6*(y-cy))/1024) for i,x,y in texels]
    return [(i,*local_uv(7,u,v)) for i,u,v in corners]


def nail_detail(raw, charts, female):
    """Paint in plate-local axes. Outside the cuticle use precisely the
    bilinear skin sample that the neighbouring unscaled triangles use."""
    atlas = np.frombuffer(raw,np.uint8).reshape(1024,1024,4).copy()
    y,x = (np.mgrid[-110:110,-100:100].astype(np.float32)+.5)/6
    rng = np.random.default_rng(489)
    for centre,(tx,ty),perimeter,tip,across in charts:
        sx,sy = np.clip(x+centre[0]-.5,0,1022), np.clip(y+centre[1]-.5,0,1022)
        ix,iy = sx.astype(int),sy.astype(int)
        a,b = (sx-ix)[:,:,None],(sy-iy)[:,:,None]
        patch = ((1-b)*((1-a)*atlas[iy,ix]+a*atlas[iy,ix+1])
                 + b*((1-a)*atlas[iy+1,ix]+a*atlas[iy+1,ix+1]))
        # Rounded plate boundary from the authored perimeter, including
        # the oblique thumbnails. Radial interpolation avoids sharp corners.
        delta = perimeter-centre
        angles = np.arctan2(delta[:,1],delta[:,0])
        theta = np.arctan2(y,x)
        radius = np.interp(theta,angles,np.linalg.norm(delta,axis=1),period=2*math.pi)
        d = np.hypot(x,y)/smooth(radius,4)
        u = (across[0]*x+across[1]*y)/max(delta@across)
        v = (tip[0]*x+tip[1]*y)/max(delta@tip)
        mask = np.clip((1.02-d)*14,0,1)
        rim = np.exp(-((d-1.045)/.084)**2)
        end = np.clip((v+.19*u*u-.80)*13,0,1)
        moon = np.clip((-v-.45*u*u-.77)*7,0,1)
        grooves = np.sin(u*61+.46*np.sin(v*5))+.45*np.sin(u*109+v)
        noise = rng.standard_normal(x.shape)
        bed = np.array([216,145,137] if female else [200,129,118])
        plate = (bed+(grooves*2+noise*1.6-u*u*12)[:,:,None]
                 +end[:,:,None]*[20,59,56]+moon[:,:,None]*[5,19,16])
        color = patch[:,:,:3]
        color += mask[:,:,None]*(plate-color)*.69 - rim[:,:,None]*[20,26,25]
        patch[:,:,3] += mask*(91+grooves*6+noise*3+end*14-patch[:,:,3])+rim*12
        atlas[ty-110:ty+110,tx-100:tx+100] = np.clip(patch,0,255)
    return atlas.tobytes()


def wet_map(raw):
    # A small unoccupied corner of the masked face atlas. Check it
    # before writing so a changed source chart cannot silently overlap.
    atlas = np.frombuffer(raw,np.uint8).reshape(1024,1024,4).copy()
    patch = atlas[48:144,968:1016]
    if patch.any():
        raise ValueError('Face chart overlaps the lid strip')
    y,x = np.mgrid[0:96,0:48]
    weight = np.sin(math.pi*x/48)
    patch[:,:,:3] = np.array([138,79,70])+np.sin(math.pi*y/96)[:,:,None]*[27,23,23]
    patch[:,:,3] = 147-50*weight*np.sin(math.pi*y/96)**3
    return atlas.tobytes()


def round_tips(mesh, points):
    """Subdivide only the distal caps. BMesh also splits adjacent edges
    so each nail and the surrounding skin still share their boundary."""
    tips = [Vector((points[i].x,-points[i].z,points[i].y)) for i in sorted(NAILS)]
    work = bmesh.new()
    try:
        work.from_mesh(mesh)
        work.normal_update()
        selected = {v for v in work.verts if abs(v.co.x)>30 and
                    any((v.co-t).length_squared<.91**2 for t in tips)}
        edges = [e for e in work.edges if all(v in selected for v in e.verts)]
        if not 10 <= len(edges) <= 2700:
            raise ValueError("Unexpected fingertip topology")
        bmesh.ops.subdivide_edges(work,edges=edges,cuts=1,smooth=.75,use_grid_fill=True)
        bmesh.ops.triangulate(work,faces=[f for f in work.faces if len(f.verts)>3])
        # A second, bounded split on the convex fingertip edge. Exclude
        # short edges and deep grooves to preserve the inset cuticles.
        work.normal_update()
        work.verts.index_update()
        ends = [Vector((points[g[0]].x,-points[g[0]].z,points[g[0]].y)) for g in PLATES]
        caps = {v for v in work.verts if abs(v.co.x)>30 and
                any((v.co-t).length_squared<.78**2 for t in ends)}
        edges = [e for e in work.edges if e.is_manifold and e.calc_length()>.066
                 and all(v in caps for v in e.verts)]
        edges.sort(key=lambda e:(-e.calc_length(),min(v.index for v in e.verts),
                                max(v.index for v in e.verts)))
        if edges:
            bmesh.ops.subdivide_edges(work,edges=edges[:960],cuts=1,smooth=.62)
        # Keep neighbouring finger triangles together when splitting the
        # result into the renderer's bounded index buffers.
        work.faces.sort(key=lambda f: f.calc_center_median().x)
        work.to_mesh(mesh)
        mesh.update()
    finally:
        work.free()


def fields(points, polygons, joints, hair, locks, *, fixed_hair=True):
    """Object-space cavity and joint fields, independent of studio illumination."""
    faces = [[i for i,uv in f] for f in polygons]
    tree = BVHTree.FromPolygons(points, faces)
    # A replaceable cut must not leave a permanent fringe in the skin.
    # Retain the original bake for all existing project and wardrobe pins.
    groom = BVHTree.FromPolygons(hair, [[i for i,uv in f] for f in locks]) if fixed_hair else None
    normals = {}
    for f in faces:
        a,b,c = [points[i] for i in f[:3]]
        n = (b-a).cross(c-a)
        for i in f:
            normals[i] = normals.get(i,Vector())+n
    knuckles = [p for name,p in joints.items() if 'finger-' in name and not name.endswith('-4')]
    creases = [(p,(joints[name[:-1]+str(int(name[-1])+1)]-p).normalized())
               for name,p in joints.items() if 'finger-' in name and name[-1] in '23']
    rays = []
    for k in range(20):
        phi = k*2.39996323
        z = math.sqrt((k+.5)/20)
        r = math.sqrt(1-z*z)
        rays.append(Vector((r*math.cos(phi),r*math.sin(phi),z)))
    charts = {slot:np.zeros((1024,1024,4),np.float32) for slot in (0,7)}
    cache = {}
    def sample(i,slot):
        if i not in cache:
            p = points[i]
            n = normals[i].normalized()
            q = n.to_track_quat('Z','Y')
            radius = 2.6 if slot==0 else 1.8
            cover = 0
            for ray in rays:
                direction = q @ ray
                dist = tree.ray_cast(p+n*.015,direction,radius)[3]
                if dist is not None:
                    cover += (1-dist/radius)
                elif slot == 0 and groom is not None:
                    d = groom.ray_cast(p+n*.015,direction,4.0)[3]
                    if d is not None:
                        cover += .70*(1-d/4)
            joint = crease = 0
            if slot == 7:
                joint = math.exp(-.95*min((p-j).length_squared for j in knuckles))
                q,d = min(creases,key=lambda pair:(p-pair[0]).length_squared)
                crease = math.exp(-.85*(p-q).length_squared)*((p-q).dot(d))
            cache[i] = np.array((cover/len(rays),joint,0,crease),np.float32)
        return cache[i]
    for f in polygons:
        if all(is_hand(u,v,points[i].x) for i,(u,v) in f):
            slot = 7
        elif all(.68 <= u <= 1 and .25 <= v <= .75 for _,(u,v) in f):
            slot = 0
        else:
            continue
        uv, attr = [], []
        plate = slot==7 and any(i in NAILS for i,_ in f)
        for i,(u,v) in f:
            u,v = local_uv(slot,u,v)
            uv.append((u*1024,(1-v)*1024))
            s = sample(i,slot).copy()
            s[2] = float(plate)
            attr.append(s)
        for k in range(1,len(f)-1):
            paint(charts[slot],[uv[0],uv[k],uv[k+1]],[attr[0],attr[k],attr[k+1]])
    return charts


def skin(raw, chart, code, slot):
    rgba = np.frombuffer(raw,np.uint8).reshape(1024,1024,4).copy()
    rgb = rgba[:,:,:3].astype(np.float32)
    cavity, joint, nail, crease = np.moveaxis(smooth(chart,2),2,0)
    rng = np.random.default_rng(103+slot+(code=='F00'))
    def noise():
        return rng.standard_normal((1024,1024),dtype=np.float32)
    # Small-scale relief and pigment are correlated but not identical.
    grain = noise()
    pores = smooth(grain,1)*2 - smooth(grain,5)*1.3
    pigment = smooth(noise(),8)*8
    base = smooth(rgb,5)
    rgb += .34*(rgb-base)
    roughness = .58 + .065*pores + .017*pigment
    rgb += (-1.8*pores+1.6*grain+1.85*pigment)[:,:,None]
    if slot==0:
        y,x = np.mgrid[0:1024,0:1024].astype(np.float32)
        u, v = x*(192/1024), abs(y*.25-136.5)
        def region(cx,cy,w,h):
            return np.exp(-((u-cx)/w)**2-((v-cy)/h)**2)
        lip = region(136,0,6.5,10.8)
        nose = region(119,0,11,9)
        cheek = region(111,27,13,16)
        forehead = region(75,0,15,24)
        eye = region(95,19,6.8,10)
        fold = region(100,17,1.05,7.6)
        # Follow the three distinct HM08 loops around the palpebral
        # opening rather than applying a horizontal band to the orbit.
        def arc(xs,ys,width):
            coord = np.interp(v,xs,ys)
            extent = np.clip(np.minimum(v-xs[0],xs[-1]-v)*.85,0,1)
            return np.exp(-((u-coord)/width)**2)*extent
        crease = arc([11,12.4,14.2,16.2,18.2,20.4,22.4,24.2],
                     [92.5,91.1,89.9,89.1,88.9,89.3,90.3,91.6],.41)
        lower = arc([12,13.5,16,18.5,20,21.5,22.4],[96.4,97.2,97.92,98,97.7,96.6,95.3],.45)
        margin = arc([12,13.7,15.1,16.6,18.1,19.5,21.4,22.4],
                     [95.6,94,93.3,92.7,92.6,92.8,93.5,95.4],.72)
        tear = region(95.9,12.5,1.31,1.15)
        under = region(100.1-.064*(v-17)**2,17,.43,5.6)
        rgb += lower[:,:,None]*[20,5,8] + tear[:,:,None]*[10,-14,-10]
        rgb -= under[:,:,None]*[10,15,12]
        # Subtle lid margin transition and the line of follicle shadows.
        rgb -= np.roll(lower,3,axis=1)[:,:,None]*[17,22,20]
        rgb += np.roll(crease,3,axis=1)[:,:,None]*[7,6,5]
        roughness -= .26*lower+.20*tear
        brow = region(84.3-.14*(v-16),17,2.1,9.5)
        rgb -= (margin*1.28+crease*.45+brow*.87)[:,:,None]*[59,55,46]
        rgb -= region(135.9,0,2.4,12)[:,:,None]*[55,50,43]
        roughness += .15*margin + .17*region(136,0,2.1,11)
        roughness -= .13*nose+.15*lip+.071*forehead+.070*cheek
        rgb += (cheek+.5*nose)[:,:,None]*[9,-3,-4] + lip[:,:,None]*[6,-21,-14]
        rgb -= eye[:,:,None]*[24,26,24] + fold[:,:,None]*[7,10,8]
        rgb -= np.maximum(0,pigment-1.7)[:,:,None]*cheek[:,:,None]*20
        if code.startswith('M'):
            chin = region(153,19,17,26)+region(130,5,3,9)
            stubble = np.maximum(chin-lip,0) * (6 + 24*(noise()>1.2))
            rgb -= stubble[:,:,None]*[1.12,.88,.7]
    else:
        line = np.exp(-((crease-.018)/.024)**2)+.54*np.exp(-((crease+.084)/.021)**2)
        fold = line*np.clip((joint-.27)*3,0,1)*(1-nail)
        rgb += joint[:,:,None]*[17,-5,-8] - fold[:,:,None]*[18,23,18]
        roughness += fold*.095
        # The separate hand chart retains nail-bed colour, a paler free
        # edge, and a less rough plate than the surrounding cuticle.
        border = np.clip(nail-smooth(nail,6),0,1)
        tint = np.array([211,148,134]) if code.startswith('M') else np.array([225,162,150])
        rgb += nail[:,:,None]*.42*(tint-rgb)+border[:,:,None]*65
        roughness -= .22*nail
    rgb *= np.clip(1-cavity[:,:,None]*[.69,.84,.90],.33,1)
    rgba[:,:,:3] = np.clip(rgb,0,255)
    rgba[:,:,3] = np.clip(roughness*255,84,211)
    return rgba.tobytes()


def body_skin(raw):
    image = np.frombuffer(raw,np.uint8).reshape(512,512,4).copy()
    y,x = np.mgrid[0:512,0:512]
    # The cavity side of the lip seam is on the separate oral UV island.
    mouth = (y>465)&(x>383)&(x<476)
    rgb = image[:,:,:3].astype(np.float32)
    grain = np.random.default_rng(170).standard_normal((512,512),dtype=np.float32)
    rgb += (grain*1.35+smooth(grain,1)*2.3)[:,:,None]
    rgb[mouth] *= [.38,.29,.25]
    image[:,:,:3] = np.clip(rgb,0,255)
    image[:,:,3] = np.clip(154+grain*5.5+mouth*42,110,230)
    return image.tobytes()


def straighten_eyes(points, faces, joints):
    """Aim the two chart centres ahead of their own pivots before animation."""
    # The fitted eye islands move with the head targets. Intersect the
    # pigment coordinates with their UV triangles, including the wider
    # bases whose two islands no longer agree with a fixed yaw offset.
    def centre(u, v):
        for face in faces:
            for k in range(1, len(face)-1):
                (i,(ax,ay)), (j,(bx,by)), (l,(cx,cy)) = face[0], face[k], face[k+1]
                area = (ax-cx)*(by-cy) - (ay-cy)*(bx-cx)
                if abs(area) < 1e-10:
                    continue
                a = ((u-cx)*(by-cy) - (v-cy)*(bx-cx))/area
                b = ((ax-cx)*(v-cy) - (ay-cy)*(u-cx))/area
                if min(a,b,1-a-b) >= -1e-6:
                    return points[i]*a + points[j]*b + points[l]*(1-a-b)
        raise ValueError('Missing iris on the fitted chart')

    rotations = {}
    for cx,cy in ((362,156),(149,362)):
        sample = centre(cx/512,1-cy/512)
        left = sample.x > 0
        pivot = joints['l-eye' if left else 'r-eye']
        yaw = -math.atan2(sample.x-pivot.x, sample.z-pivot.z)
        if left in rotations or not abs(yaw) < .22:
            raise ValueError('Unexpected iris placement')
        rotations[left] = pivot, math.sin(yaw), math.cos(yaw)
    for p in points:
        pivot, s, c = rotations[p.x > 0]
        local = p-pivot
        p.x = pivot.x+local.x*c+local.z*s
        p.z = pivot.z-local.x*s+local.z*c


def eyes(raw):
    image = np.frombuffer(raw,np.uint8).reshape(512,512,4).copy()
    rgb = image[:,:,:3].astype(np.float32)
    y,x = np.mgrid[0:512,0:512].astype(np.float32)
    rng = np.random.default_rng(940)
    for cx,cy,offset in [(362,156,-3),(149,362,3)]:
        # Recentre the original pigment and all superimposed details as
        # one field. Leave the outer sclera and unrelated UV islands alone.
        band = np.hypot(x-cx,y-cy)<91
        rgb[band] = image[y[band].astype(int)+offset,x[band].astype(int),:3]
        r = np.hypot(x-cx,y-cy)
        phi = np.arctan2(y-cy,x-cx)
        iris = np.clip((59-r)*.6,0,1)
        def rays(count):
            return np.interp(phi+.022*np.sin(.14*r+phi*7),np.arange(count)*2*math.pi/count,
                             rng.normal(size=count),period=2*math.pi)
        spokes = rays(152)
        gaps = rays(54)
        collarette = np.exp(-((r-32-3*gaps)/3.7)**2)
        rim = np.exp(-((r-55+.6*spokes)/4.2)**2)
        fiber = np.clip(1+.14*spokes+.105*gaps+.165*collarette,.52,1.82)
        radial = np.clip((r-18)*.44,0,1)
        # Mix some local luminance into the saturated source pigment.
        tint = rgb*[.43,.70,.78]+rgb.mean(axis=2)[:,:,None]*[.46,.47,.41]+[6,4,2]
        iris_color = 5+tint*((1-.65*rim)*fiber*radial)[:,:,None]
        rgb += iris[:,:,None]*(iris_color-rgb)
        shade = np.clip((cy-y+7)/61,0,1)*np.clip((128-r)/40,0,1)
        rgb *= 1-.69*shade[:,:,None]
        image[:,:,3][band] = np.clip(255*(1-.60*shade[band]),0,255)
    image[:,:,:3] = np.clip(rgb,0,255)
    return image.tobytes()


LOWER_LID = [72,53,5080,50,47,44,41,36,33,30]


def eyelid_points(points, row, sign):
    return [points[i if sign<0 else (11695 if i==5080 else i+6784)] for i in row]


def lid_weights(a,b,t,rig,weights):
    # Interpolate the skin influences along the rim. Both wet margin
    # and hair roots share the translation of their underlying eyelid.
    left,right = [weights(p,'skin',rig,True) for p in (a,b)]
    pairs = [(j,left.get(j,0)*(1-t)+right.get(j,0)*t) for j in sorted(left.keys()|right.keys())]
    pairs = sorted([(j,w) for j,w in pairs if w>.00001],key=lambda pair:-pair[1])[:4]
    pairs += [(0,0)]*(4-len(pairs))
    ids,values = zip(*pairs)
    return (*ids,*(w/sum(values) for w in values))


def split_wedges(verts, indices):
    """Rejoin an edge midpoint to the opposite corner after local subdivision.

    A tessellated polygon can leave both half edges and the original full
    edge in a thin triangle. A subsequent sculpt can flatten that triangle.
    Preserve every vertex and the order of the mesh's boundary edges.
    """
    n = len(indices) // 3
    if not 1 <= n <= 4096 or len(indices) != 3 * n or not 1 <= len(verts) <= 4096:
        raise ValueError('Unexpected triangle partition')
    # ACL3 vertices store XYZ and normal first, with UV at bytes 44–51.
    data = np.frombuffer(b''.join(raw for _, raw in verts.values()), '<f4').reshape((-1, 13))
    xyz = data[:,:3].astype(np.float64)
    normals = data[:,3:6].astype(np.float64)
    uv = data[:,11:13].astype(np.float64)
    triangles = np.asarray(indices).reshape((-1, 3))
    p = xyz[triangles]
    sides = np.roll(p, -1, axis=1) - p
    lengths = np.sum(sides*sides, axis=2)
    area = np.linalg.norm(np.cross(sides[:,0], sides[:,1]), axis=1)
    narrow = np.flatnonzero(area < .02*np.max(lengths, axis=1))
    if not len(narrow):
        return
    owners = {}
    for j,(x,y,z) in enumerate(triangles.tolist()):
        for a,b,c in ((x,y,z),(y,z,x),(z,x,y)):
            key = min(a,b),max(a,b)
            owners.setdefault(key,[]).append((j,a,b,c))

    def quality(a, b, c):
        i,j,k = xyz[[a,b,c]]
        cross = np.cross(j-i,k-i)
        scale = max(np.dot(u,u) for u in (j-i,k-i,k-j))
        length = np.linalg.norm(cross)
        return length > .04*scale and min(normals[[a,b,c]] @ cross) > .8*length

    def chart(a,b,c):
        u,v = uv[b]-uv[a],uv[c]-uv[a]
        return u[0]*v[1]-u[1]*v[0]

    # Work from the original adjacency, using each face at most once.
    used = set()
    for j in narrow:
        if j in used:
            continue
        a,b,c = np.roll(triangles[j],-np.argmax(lengths[j])).tolist()
        # A shared UV midpoint distinguishes a split edge from an
        # intentionally narrow strip or an authored material seam.
        if np.max(np.abs(uv[c]-.5*(uv[a]+uv[b]))) > 2e-6:
            continue
        if np.linalg.norm(xyz[c] - .5*(xyz[a]+xyz[b])) > .05*np.linalg.norm(xyz[b]-xyz[a]):
            continue
        pair = owners[min(a,b),max(a,b)]
        opposite = [(k,d) for k,x,y,d in pair if x == b and y == a and k != j]
        if len(pair) != 2 or len(opposite) != 1:
            continue
        k,d = opposite[0]
        if k in used or c == d or (min(c,d),max(c,d)) in owners:
            continue
        # The opposite triangle establishes the UV winding. Check both
        # new faces against that winding and all three surface normals.
        sign = chart(b,a,d)
        if not (sign*chart(c,a,d)>0 and sign*chart(d,b,c)>0):
            continue
        if not (quality(c,a,d) and quality(d,b,c)):
            continue
        indices[j*3:j*3+3] = c,a,d
        indices[k*3:k*3+3] = d,b,c
        owners[min(c,d),max(c,d)] = []
        used.update((j,k))


def refine_expression(mesh, joints):
    """Subdivide curved lid and mouth contours before partitioning the face."""
    work = bmesh.new()
    try:
        work.from_mesh(mesh)
        work.normal_update()
        work.verts.index_update()
        zones = [[], [], []]
        for edge in work.edges:
            if not edge.is_manifold:
                continue
            p = (edge.verts[0].co+edge.verts[1].co)*.5
            eye = joints[11 if p.x > 0 else 21]
            if -p.y < eye.z+.38:
                continue
            v = p.z-eye.y
            orbital = ((p.x-eye.x)/1.85)**2+((v+.19)/.99)**2
            oral = (p.x/3.14)**2+((v+abs(joints[13].y-eye.y))/1.34)**2
            if orbital < 1:
                zone = 0 if p.x > 0 else 1
            elif oral < 1:
                zone = 2
            else:
                continue
            length = edge.calc_length()
            if length > .076:
                a,b = sorted(v.index for v in edge.verts)
                zones[zone].append((-length,a,b,edge))
        # A shared interior edge adds two triangles, including at an
        # existing material seam. Preserve both 4,096-triangle partitions.
        edges = [row[3] for group,limit in zip(zones,(234,234,126)) for row in sorted(group)[:limit]]
        if not all(zones) or len(edges) > 594:
            raise ValueError('Unexpected face contour')
        bmesh.ops.subdivide_edges(work,edges=edges,cuts=1,smooth=.56)
        work.to_mesh(mesh)
        mesh.update()
    finally:
        work.free()


def wet_path(points, sign):
    # The inner lip uses its own mirror indices in HM08.
    return [points[i+(6596 if sign>0 else 0)]
            for i in [6765,6766,6782,6771,6772,6774,6776,6777,6778,6770]]


def wet_distance(k):
    return .09+.878*k/54


def seat_eyes(points, eyes, joints, scale):
    """Translate the globe and its pivot together to the lid opening."""
    shifts = {}
    for sign, key in ((-1, 'r-eye'), (1, 'l-eye')):
        path = wet_path(points, sign)
        def margin(k):
            at = wet_distance(k)*(len(path)-1)
            return path[int(at)].lerp(path[int(at)+1], at%1)
        inner, outer = margin(0), margin(54)
        offset = .5*(inner.x+outer.x)-joints[key].x
        if not abs(offset)*scale <= .24:
            raise ValueError('Unsupported eye placement')
        # The socket falls away towards the temple. A purely lateral
        # translation of the sphere can push the sclera through the cheek.
        # Retain clearance along the outer quarter of the measured rim.
        rise = outer-margin(41)
        if not abs(rise.x)*scale >= .15:
            raise ValueError('Missing lateral eye margin')
        slope = rise.z/rise.x
        # Allow up to 0.2 mm laterally for the receding outer corner.
        # Include the extra travel in the depth fit as well.
        lateral = offset + sign*min(.02/scale, max(0., -offset*slope)*.12)
        depth = min(0., lateral*slope)
        if abs(lateral)*scale > .24 or abs(depth)*scale > .235:
            raise ValueError('Unsupported outer eye margin')
        shifts[sign] = Vector((lateral, 0, depth))
        joints[key] += shifts[sign]
    for p in eyes:
        p += shifts[1 if p.x>0 else -1]


def wet_rim(points, rig, weights):
    """A small, tapered lower meniscus from skin to the ocular surface."""
    vertices,indices = [],[]
    for sign in (-1,1):
        path = wet_path(points, sign)
        for k in range(55):
            t = wet_distance(k)
            at = t*(len(path)-1)
            a,b = path[int(at):int(at)+2]
            row = lid_weights(a,b,at%1,rig,weights)
            root = a.lerp(b,at%1)
            taper = .16+.84*math.sin(math.pi*t)**.67
            for j in range(4):
                f = j/3
                point = root + Vector((0,(-.009+.032*f)*taper,
                                       (.017*math.sin(f*math.pi)-.022*f)*taper))
                normal = Vector((sign*1.37*(t-.55),.04+.64*f,.98-.19*f)).normalized()
                vertices.append(struct.pack('<6f4B6f',*point,*normal,*row,(972+39*t)/1024,(55+82*f)/1024))
                if k and j:
                    i = len(vertices)-1
                    indices.extend([i-5,i-4,i,i-5,i,i-1])
    return vertices,indices


def attachment_surface(chunks):
    """Use the exported face triangles, excluding the separate wet margin."""
    points, skin, faces = [], [], []
    for vertices, indices in chunks:
        start = len(points)
        for key, (_, data) in vertices.items():
            if key[0] == 'rim':
                break
            points.append(Vector(struct.unpack_from('<3f', data)))
            skin.append(struct.unpack_from('<4B4f', data, 24))
        end = len(points)
        for i in range(0, len(indices), 3):
            row = tuple(start+k for k in indices[i:i+3])
            if max(row) < end:
                faces.append(row)
    if not faces:
        raise ValueError('Missing fitted skin')
    def attachment(p, face):
        # Blink and brow controls are translations in the head frame.
        # Interpolate the final normalized weights on this exact triangle.
        a, b, c = faces[face]
        u, v, w = points[b]-points[a], points[c]-points[a], p-points[a]
        n = u.cross(v)
        if n.length_squared < 1e-12:
            raise ValueError('Degenerate facial attachment')
        s = w.cross(v).dot(n)/n.length_squared
        t = u.cross(w).dot(n)/n.length_squared
        if min(1-s-t,s,t) < -.001:
            raise ValueError('Outside facial attachment')
        row = {}
        for vertex, share in ((a, 1-s-t), (b, s), (c, t)):
            data = skin[vertex]
            for joint, value in zip(data[:4], data[4:]):
                row[joint] = row.get(joint,0) + max(0,share)*value
        pairs = [(joint, w) for joint,w in sorted(row.items()) if w > 1e-6]
        if not 1 <= len(pairs) <= 4:
            raise ValueError('Unsupported facial attachment weights')
        pairs.extend([(0,0)]*(4-len(pairs)))
        ids, values = zip(*pairs)
        total = sum(values)
        return (*ids, *(w/total for w in values))

    return BVHTree.FromPolygons(points, faces, all_triangles=True), attachment


def lashes(points, rig, weights, female, *, surface=None):
    # The lashes follow a sampled edge of the upper or lower lid. Each
    # tapered ribbon carries the weights of its root to avoid opening a gap.
    restyle = surface is not None
    upper = [102,60,57,54,1,0,6,9,12,15,18]
    lower = LOWER_LID
    rng = random.Random(79)
    vertices, indices = [], []
    for sign in (-1,1):
        for row, count in [(upper,91),(lower,45)]:
            path = eyelid_points(points,row,sign)
            top = row is upper
            for i in range(count):
                along = (i+rng.random())/count
                t = .095+.87*along if top else .15+.815*along
                if restyle and not top:
                    # Keep the roots in order. Cluster the shorter lower
                    # lashes in groups with irregular gaps between them.
                    t += .010*math.sin(51*along+sign)+.004*math.sin(67*along-2*sign)
                at = t*(len(path)-1)
                root = path[int(at)].lerp(path[int(at)+1],at%1)
                if restyle:
                    tree, attach = surface
                    root, _, triangle, _ = tree.find_nearest(root, .05)
                    if root is None:
                        raise ValueError('Missing lash attachment')
                    influence = attach(root, triangle)
                else:
                    influence = lid_weights(path[int(at)],path[int(at)+1],at%1,rig,weights)
                length = (.56 if top else .195)*(.40+.6*math.sin(t*math.pi))*(1.18 if female else 1)
                length *= rng.uniform(.70,1.14)
                spread = sign*(t-.31+rng.uniform(-.24,.24))
                start = len(vertices)
                bend = rng.uniform(.35,.63) if top else rng.uniform(-.64,-.23)
                drift = rng.uniform(-.025,.025)
                if restyle:
                    # Neighbouring hairs fan into small groups. Break the
                    # repeated silhouette while keeping each root on its lid.
                    tuft = math.sin(23*t+sign*.9)
                    length *= .94+.14*tuft+.08*math.cos(49*t)
                    spread += sign*(.09*math.sin(71*t)+.05*tuft)
                    bend += .074*tuft
                    if not top:
                        # Keep adjacent roots in order. Bend and length
                        # follow local groups, with shorter hairs between.
                        fan = 41*along-sign+.83*math.sin(17*along+sign)
                        length *= max(.74,1.02+.26*math.cos(fan)+4.5*drift)
                        spread += sign*(.27*math.sin(fan)+.11*tuft)
                        bend *= 1.12+.29*tuft+3.5*drift
                offset = .003 if top else (-.005 if restyle else .026)
                for step in range(6):
                    f = step/5
                    curve = bend*f*f-.072*f if top else bend*f
                    center = root+Vector((spread*length*f+drift*f*(1-f),
                                          curve*length+offset*(1-f),
                                          -.005+length*f*(.93-.23*f)))
                    # Retain a finite tip above SceneMesh's triangle area floor.
                    width = (.0105 if top else .005)*(1-.83*f)
                    for d in [-width,width]:
                        p = center+Vector((d,0,0))
                        vertices.append(struct.pack('<6f4B6f', *p,0,0,1,*influence,0,0))
                    if step:
                        k = start+step*2
                        indices.extend([k-2,k-1,k,k,k-1,k+1])
    return (struct.pack('<3I',8,len(vertices),len(indices))+b''.join(vertices)
            +struct.pack('<%dH'%len(indices),*indices))


def comb_chart(image, dark, light):
    """Five strand groups in the scalp-only part of the existing 512 atlas."""
    rng = np.random.default_rng(4071)
    y, x = np.mgrid[0:152, 0:44]
    t = np.clip(((y+.5)/512-.045)/.20, 0, 1)
    for tile in range(5):
        start = 288 + 44*tile
        density = np.zeros_like(t)
        color = np.zeros_like(t)
        # Staggered tips and wisps split the silhouette into smaller
        # clumps. Keep enough coverage at the ordinary lower mip levels.
        count = (24, 21, 20, 18, 18)[tile]
        for i in range(count):
            u = (i+rng.random())/count
            phase = rng.uniform(-math.pi, math.pi)
            drift = math.sin(phase)*2.2 + rng.uniform(-.95, .95)
            center = 3 + 38*u + t*drift + np.sin(phase+4*t)*(.55+.9*t)
            width = rng.uniform(.48, 1.21)*(.68+.43*math.sin(math.pi*u))
            if tile == 4:
                width *= 1.26
            span = rng.uniform(.71, 1.12) if i%3 else rng.uniform(.45, .84)
            taper = np.clip((span-t)*6, 0, 1) * np.clip((t-rng.uniform(-.18, .035))*12, 0, 1)
            thread = np.exp(-((x-center)/width)**2) * (.095+.905*taper)
            density += thread
            color += thread*rng.uniform(.13, .96)
        color = (color/np.maximum(density, .01))[:, :, None]
        tint = dark+color*(np.asarray(light)-dark)
        # Small gaps in a covered centre can survive minification
        # without discarding the entire card at a distance.
        core = np.clip(1-((x-21.5)/20)**2, 0, 1)
        # The overlapping foundation extends to the crown. Outer
        # lengths transition to sparse tips and flyaways.
        if tile:
            core *= np.clip((1.01-t)*3.7, 0, 1)
        image[:152, start:start+44, :3] = tint*(.71+.29*np.sin(t*math.pi))[:, :, None]
        # Separate the outer locks into fine strands and thicker tufts.
        # Keep a dense root so the atlas can still be minified.
        phase = 1.71*tile
        cluster = .48+.52*np.sin(phase+.21*x+1.3*np.sin(phase+2*t))**2
        backing = (224, 144, 122, 94, 72)[tile]
        if tile == 0:
            # Translucent striations at the roots, a solid bed higher
            # up. Ease in the backing over the first few millimetres.
            flow = np.clip((t-.067)*7.7,0,1)
            backing = backing*(.08+.92*flow)
            density *= .47+.53*flow
        if tile in (1, 2, 3):
            backing = backing * cluster * np.clip((.90-t)*3.9,0,1)
            density *= .70+.46*cluster
        image[:152, start:start+44, 3] = np.clip(205*density+backing*core, 0, 255)


def brows(raw, female, *, restyle=False):
    image = np.frombuffer(raw,np.uint8).reshape(512,512,4).copy()
    a = image[:,:,3].astype(np.float32)
    # Retain the high-frequency strokes instead of turning the source's
    # semi-transparent brow tint into a single opaque strip.
    image[:,:,3] = np.clip(a*.53-60+1.24*(a-smooth(a,5)),0,255)
    warm = np.maximum(0,1.3-a/185)[:,:,None]
    image[:,:,:3] = np.clip(image[:,:,:3]*.84+warm*[78,59,48]+32,0,255)
    # A separate strip inside the unused margin stores a range of strand
    # pigments. No brow vertex addresses it. Roots and tips take less light.
    # Each strand selects a narrow interval of this ramp with two
    # different u values. Vary absorption across and along each lock.
    y,x = np.mgrid[0:152,0:512]
    t = x/511
    rng = np.random.default_rng(791)
    axis = x+.9*np.sin(y*.041+.021*x)
    noise = np.interp(axis.ravel(),np.arange(512),rng.normal(size=512)).reshape(x.shape)
    t = np.clip(t+.115*noise+.06*np.sin(2*axis),0,1)[:,:,None]
    color = ([40,27,20],[164,122,92]) if female else ([19,15,14],[91,72,57])
    ramp = color[0]+t*(np.array(color[1])-color[0])
    image[:152,:,:3] = ramp*(.72+.28*np.sin(np.linspace(0,math.pi,152)))[:,None,None]
    image[:152,:,3] = np.clip(158+noise*87,0,255)
    if restyle:
        # The edited brow is made of separate tapered strands. Mip
        # rejection inside a strand leaves loose ends beside the tail.
        image[:152, :282, 3] = np.maximum(197, image[:152, :282, 3])
        comb_chart(image, *color)
    return image.tobytes()


def hair(raw, female):
    tex = np.frombuffer(raw,np.uint8).reshape(1024,1024,4).copy()
    y,x = np.mgrid[0:1024,0:1024]
    rng = np.random.default_rng(81)
    # Follow the two different UV flows on the bulk of each haircut.
    if female:
        # The diagonal parting uses a rotated UV island.
        axis = x + 6*np.sin(.012*y+x*.003)
        axis = np.where((y<395)&(x<770)&(x>300),axis-.55*y,axis)
    else:
        axis = x + 13*np.sin(.016*y+.004*x) + np.where(y>535,.12,.51)*y
    strand = np.interp(axis.ravel(),np.arange(-600,2000),rng.normal(size=2600)).reshape(x.shape)
    gain = np.clip(.94+.225*strand+.083*np.sin(axis*.32),.30,1.7)
    # Break up the hard silhouette where the shell texture feathers.
    alpha = tex[:,:,3].astype(np.float32)
    edge = np.clip((250-smooth(alpha,9))/80,0,1)
    tex[:,:,3] = np.clip(alpha*(1-edge*(.46-.34*strand)),0,255)
    tex[:,:,:3] = np.clip(tex[:,:,:3]*gain[:,:,None],0,255)
    return tex.tobytes()


def soften_cut(mesh, pivot):
    """Split the longest exposed edges of the shell with conforming
    neighbour splits. Keep separate overlapping cards disconnected."""
    work = bmesh.new()
    try:
        work.from_mesh(mesh)
        work.normal_update()
        # Long edges of the outer cut dominate the angular silhouette.
        # Every interior split adds two triangles after tessellation.
        work.verts.index_update()
        candidates = [e for e in work.edges if e.is_manifold and
                      all(v.co.z > pivot.y and -v.co.y > pivot.z-9 for v in e.verts)]
        candidates.sort(key=lambda e:(-e.calc_length(),min(v.index for v in e.verts),
                                      max(v.index for v in e.verts)))
        limit = (4050-sum(len(f.verts)-2 for f in work.faces))//2
        if limit > 0 and candidates:
            bmesh.ops.subdivide_edges(work,edges=candidates[:limit],cuts=1,smooth=.68)
            work.to_mesh(mesh)
            mesh.update()
    finally:
        work.free()


def groom(hair, polygons, rig, female, body, skin, weights, *, surface=None):
    """Fit tapered ribbon clumps to the original cut in bind space (cm)."""
    restyle = surface is not None
    tree = BVHTree.FromPolygons(hair, [[i for i,uv in f] for f in polygons])
    face = BVHTree.FromPolygons(body, [[i for i,uv in f] for f in skin])
    pivot = Vector((0,rig[11].y,rig[11].z))
    center = pivot+Vector((0,0,-6))
    rng = random.Random(8100+int(female))
    vertices, indices = [], []

    def pack():
        return (struct.pack('<3I',6,len(vertices),len(indices))+b''.join(vertices)
                +struct.pack('<%dH'%len(indices),*indices))

    guide = 0

    def ribbon(path, normals, width, pigment, influence=(4,0,0,0,1,0,0,0), *, rows=None):
        nonlocal guide
        start = len(vertices)
        band = min(.016,width*.38)
        if restyle and len(path) == 17:
            if guide < 288:
                tile = 0
            elif guide < 492 or guide % 4 == 0:
                tile = 4
            else:
                tile = 1 + min(2, int(pigment*3))
            guide += 1
            pigment = (310+44*tile)/512
            band = 21/512
        for k,(p,n) in enumerate(zip(path,normals)):
            t = k/(len(path)-1)
            tangent = path[min(k+1,len(path)-1)]-path[max(0,k-1)]
            lateral = tangent.cross(n).normalized()
            extent = width*(.11+.89*max(0,math.sin(math.pi*t))**.68-.032*t)
            row = rows[k] if rows is not None else influence
            for s in (-1,1):
                q = p+lateral*(s*extent)
                vertices.append(struct.pack('<6f4B6f', *q,*n,*row,pigment+s*band,.045+t*.20))
            if k:
                j = start+2*k
                indices.extend((j-2,j-1,j,j,j-1,j+1))

    def guides(layer, f):
        # f runs from the face border around the temple towards the nape.
        if female and layer==2:
            # Shorter strands travel along the fringe instead of following
            # the much deeper side panels through the temple.
            f = 1.49*f-.012
            return [(2.8-1.6*f,9.7+1.6*f,-1.2-3.4*f),(2.7-2*f,8.1+1.6*f,.95-2.7*f),
                    (2.65-3.65*f,6.2+2.3*f,2.15-1.8*f),(1.7-5*f,4.2+2*f,2.93-1.48*f),
                    (-.8-4.8*f,2.43+1.86*f,3.53-1.8*f),(-4.4-3.3*f,.91+1.2*f,3.35-1.85*f),
                    (-7.6-1.15*f,-.96+1.5*f,2.43-1.6*f),(-8.5-.48*f,-4+2*f,1.13-2*f)]
        if female:
            side = -1 if layer==0 else 1
            start = (2.7,7.8+3.1*f,1-9*f)
            if side<0:
                mid = [(.4-3*f,3.6+6*f,3.4-6*f),(-6-2*f,.6+5*f,2.6-7*f)]
            else:
                mid = [(5+f,4.9+4*f,1-6*f),(6.4+2*f,.9+5*f,.4-7*f)]
            return [start,*mid,(side*(8+2*f),-3.3,-.2-6*f),
                    (side*(6.8+2*f),-8.4,-.6-6*f),(side*(4.6+2*f),-11.3,-1.3-7*f)]
        if layer==0:
            x = -6.85+13.7*f
            arch = .26*math.cos(1.2*x)+.17*math.sin(2.2*x)
            return [(x,4.31-.03*x*x+arch,2.1-.058*x*x),
                    (x-.3,4.40-.03*x*x+arch,3.76-.056*x*x),
                    (x-.69,5.35-.032*x*x,4.79-.061*x*x),
                    (x-.46,6.81-.033*x*x,4.18-.065*x*x),
                    (x+.67,8.60-.029*x*x,2.82-.058*x*x),
                    (x+1.42,10.3-.052*x*x,.92-.05*x*x),
                    (x+1.75,12.0-.061*x*x,-2.24),(x+.85,11.4-.069*x*x,-7)]
        side = -1 if layer==1 else 1
        return [(side*6,3+5.8*f,1-3*f),(side*7.7,2+5.8*f,-2-4*f),
                (side*8.4,1+5.8*f,-6-4*f),(side*7,-1+6*f,-12-3*f)]

    # Project guide samples from outside and smooth panel discontinuities.
    # Tiny offsets are shared within each lock, with a few freer tips.
    counts = [19,22,65] if female else [76,15,15]
    count = 17
    for layer,locks in enumerate(counts):
        for lock in range(locks):
            f = (lock+rng.random())/locks
            controls = [pivot+Vector(q) for q in guides(layer,f)]
            curve,normals = [],[]
            for k in range(count):
                u = k/(count-1)
                if not female and layer==0:
                    # Spend more segments at the tight root bend.
                    u = u*(.61+.39*u)
                u *= len(controls)-1
                j = min(int(u),len(controls)-2)
                goal = controls[j].lerp(controls[j+1],u-j)
                n = (goal-center).normalized()
                p = tree.ray_cast(center+n*27,-n,24)[0]
                if p is None or ((female or layer==0) and (p-goal).length>3.0):
                    p = goal
                if female and layer==2:
                    # Keep the visible edge of the fringe in front of the shell.
                    p = goal.lerp(p,.32)
                    p.z = max(p.z,goal.z)
                    p.y -= .49*math.sin(math.pi*k/(count-1))
                    if k < 3:
                        p.y -= .83*(1-k/3)**2
                if not female and layer==0 and k<=5:
                    p = goal.lerp(p,.22)
                    p.z = max(p.z,goal.z)
                if not female and k==0 and layer==0:
                    scalp = face.ray_cast(goal+Vector((0,0,5)),Vector((0,0,-1)),10)[0]
                    if scalp is not None:
                        p = scalp
                curve.append(p)
                normals.append(n)
            for _ in range(2):
                curve = [curve[0]]+[(a+2*b+c)/4 for a,b,c in zip(curve,curve[1:],curve[2:])]+[curve[-1]]
            # Smooth against the outer envelope, including the wide cards
            # above the part. A sparse guide alone sinks below curved spans.
            if (female and layer==2) or (not female and layer==0):
                corrections = []
                for k,(p,n) in enumerate(zip(curve,normals)):
                    hit = tree.ray_cast(p+4*n,-n,4)[0]
                    delta = (hit-p).length if hit is not None else 0
                    corrections.append(min(1.4,delta)*min(1,k/2))
                for k,(p,n) in enumerate(zip(curve,normals)):
                    curve[k] = p+n*max(corrections[k],sum(corrections[max(0,k-1):k+2])/3)
            sides = [(curve[min(k+1,count-1)]-curve[max(0,k-1)]).cross(n).normalized()
                     for k,n in enumerate(normals)]
            phase = rng.uniform(-math.pi,math.pi)
            lock_tone = rng.uniform(.20,.55)
            for strand in range(10):
                if len(vertices)+2*count > 4096:
                    yield pack()
                    vertices,indices = [],[]
                spread = rng.uniform(-.24,.24)
                amplitude = rng.uniform(.02,.24)
                root = rng.uniform(-.23,.36)
                swing = rng.uniform(.65,1.15)
                stray = strand==0
                wander = rng.uniform(-.45,.45)
                freq = rng.uniform(5,13)
                end = rng.uniform(-.86,.86) if stray else rng.uniform(-.27,.27)
                path = []
                for k,(p,n,side) in enumerate(zip(curve,normals,sides)):
                    t = k/(count-1)
                    lift = amplitude+.083*math.cos(phase+12*t)+(.28 if stray else .065)*math.sin(math.pi*t)
                    if female and layer==2:
                        lift += .34*math.sin(math.pi*t)
                    elif not female and layer==0:
                        lift += .165*math.sin(math.pi*t)
                    offset = side*(spread+.09*math.sin(phase+9*t)+end*t**3
                                   +wander*math.sin(freq*t)*(.54 if stray else .20))
                    offset.y += root*(1-t)**5+end*t**6
                    if not female and layer==0:
                        offset.x += swing*math.sin(phase+7*t)*.29
                        offset.y += .14*math.cos(phase+9*t)
                        # Recess roots into the scalp, not the outer shell.
                        offset.z += .14*math.sin(2*math.pi*t)
                        offset.x += wander*math.cos(5*t)
                        offset.y += .14*(1-t)**3
                    path.append(p+n*(lift-.24*(1-t)**8)+offset)
                if not female and layer:
                    # Don't bridge the clipped ear with a horizontal strand.
                    if any((a-b).length>2.0 for a,b in zip(path,path[1:])):
                        continue
                # Smooth the individual bend after lock offsets, keeping
                # the scalp root and fine tapered ends fixed.
                path = [path[0]]+[(a+2*b+c)/4 for a,b,c in zip(path,path[1:],path[2:])]+[path[-1]]
                if not female and layer==0:
                    # Vary the point where short locks leave the forehead.
                    for k in range(5):
                        path[k].y += (-.17+.15*math.sin(phase)+.34*wander)*(1-k/5)**2
                    path[0].z -= .34
                    # Round the turn in side view, including the part
                    # revealed by the smaller strands at the front.
                    for k in range(1,5):
                        path[k] = (path[k-1]+path[k]*2+path[k+1])/4
                width = rng.uniform(.006,.011) if stray else rng.uniform(.009,.032)
                if female and layer==2 and lock%5==0 and lock>6:
                    # A few fine strands break up the leading edge.
                    path = [p+Vector((0,-.25,.13))*math.sin(math.pi*k/(count-1))
                            for k,p in enumerate(path)]
                if female and layer==2:
                    # Keep the sweep above the eye. The outermost
                    # flyaways must also follow the bent lock.
                    for p in path:
                        zone = math.exp(-((p.x+3.36)/3.5)**2)
                        p.y += zone*.69*max(0,1-f)**2
                pigment = min(.87,max(.04,lock_tone+rng.uniform(-.17,.23)))
                ribbon(path,normals,width,pigment)
    if vertices:
        yield pack()
    vertices,indices = [],[]
    if restyle and guide != 1060:
        raise ValueError("Unexpected number of fitted guides")
    if restyle:
        face, attach = surface
    # Brow roots can fall in the blend between the head, brow and
    # upper lid. Use their local skin weights through both blinks.
    for sign in (-1,1):
        for hair_index in range(240):
            t = (hair_index+rng.random())/255+.007
            x = 1.32+4.05*t
            arch = .99+.51*math.sin(t*2.64)
            y = arch+rng.uniform(-.23,.16)*(1-.55*t)+(.09 if female else 0)
            length = rng.uniform(.23,.67)
            if restyle:
                # A deeper bed towards the nose and a tapered outer third.
                # The medial hairs grow more vertically than the tail.
                arch = .87+.56*math.sin(t*2.48)-.16*t**4
                y = arch+rng.uniform(-.31,.19)*(1-.61*t)+(.09 if female else 0)
                length *= .84+.21*math.sin(t*math.pi)-.28*t**4
                curl = rng.uniform(-.13,.14)
            path,normals,rows = [],[],[]
            for k in range(4):
                u = k/3
                a = x + length*u*(.45+.80*t)
                b = y + length*(u*(.82-1.00*t)-.29*u*u)
                if restyle:
                    a = x + length*u*(.17+1.12*t+.31*u+curl)
                    b = y + length*(u*(1.12-1.26*t+curl)-.26*u*u)
                origin = pivot+Vector((sign*a,b,5))
                p,n,triangle,_ = face.ray_cast(origin,Vector((0,0,-1)),6)
                if p is None:
                    break
                if restyle:
                    # A hair can cross from a moving lid to the forehead.
                    # Bind each pair to its own patch of the final surface
                    # and let the shaft skim the curved skin at the tail.
                    rows.append(attach(p, triangle))
                    lift = .039*math.sin(math.pi*u)+.038*u
                    path.append(p + n*lift)
                else:
                    path.append(p+Vector((0,0,.029+.043*math.sin(math.pi*u))))
                normals.append(n)
            if len(path)==4:
                if restyle:
                    width = rng.uniform(.007,.015)*(.99-.23*t**3)
                    ribbon(path,normals,width,rng.uniform(.21,.53),rows=rows)
                else:
                    influence = lid_weights(path[0],path[0],0,rig,weights)
                    ribbon(path,normals,rng.uniform(.005,.013),rng.uniform(.21,.53),influence)
    if vertices:
        yield pack()
