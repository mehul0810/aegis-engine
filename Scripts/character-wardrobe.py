"""Offline validation for the three paired ACL2/ACL3 wardrobe fits. Distances are in cm."""
import hashlib
import math
import struct

# Use existing, independently modeled outfits from the pinned archive. The
# underlying actor retains their own hair, eyes, complexion and stature.
ALTERNATES = {'M00': '03', 'F00': '02', 'M01': '02'}
# Local cheek fullness (mm) and signed left/right cheek difference (mm).
CHEEKS = {'M00': (.8, .7), 'F00': (1.6, -.5), 'M01': (-1.2, .9)}


def pair(code, preset):
    if code not in ALTERNATES or ALTERNATES[code] == preset[8]:
        raise ValueError('Expected two different wardrobe fits')
    return ((code, preset), (code+'-alt', preset[:8]+(ALTERNATES[code],)+preset[9:]))


def surfaces(parts, slots_count=7):
    """Measure the emitted triangles after mask, triangulation and UV splitting."""
    if slots_count not in (2, 7, 9) or not slots_count <= len(parts) <= 24:
        raise ValueError('Unexpected mesh count')
    slots = [([], []) for _ in range(slots_count)]
    for part in parts:
        slot, count, size = struct.unpack_from('<3I', part)
        if (slot >= slots_count or not 3 <= count <= 4096 or not 3 <= size <= 12288 or
                size % 3 or len(part) != 12+52*count+2*size):
            raise ValueError('Invalid wardrobe part')
        points, faces = slots[slot]
        base = len(points)
        for i in range(count):
            p = struct.unpack_from('<3f', part, 12+52*i)
            if not all(abs(v) <= 230 for v in p):
                raise ValueError('Invalid wardrobe position')
            points.append(p)
        for triangle in struct.iter_unpack('<3H', memoryview(part)[12+52*count:]):
            if max(triangle) >= count:
                raise ValueError('Invalid wardrobe index')
            faces.append(tuple(base+i for i in triangle))
    if any(not triangles for _, triangles in slots):
        raise ValueError('Incomplete wardrobe surfaces')
    return slots


def envelope(points, height):
    """Four horizontal silhouettes across the hips, waist, rib cage and shoulders."""
    result = []
    for ratio in (.48, .58, .68, .78):
        section = [(x, z) for x, y, z in points if abs(y/height-ratio) < .05]
        if not section:
            raise ValueError('Garment misses torso')
        xs, zs = zip(*section)
        if not min(xs) < -6 or not max(xs) > 6 or max(zs)-min(zs) < 6:
            raise ValueError('Incomplete garment silhouette')
        result.extend((min(xs), max(xs), min(zs), max(zs)))
    return result


def opening(point, rig, short_sleeves):
    # The authored neck and sleeve openings are rings, so the covered
    # skin extends underneath them. Reject crossings outside these zones.
    if math.dist(point, rig[3]) <= 12:
        return 'neck'
    for base in (5, 15):
        if short_sleeves:
            centre = [(a+b)*.5 for a,b in zip(rig[base+3], rig[base+4])]
        else:
            centre = rig[base+5]
        if math.dist(point, centre) <= 9:
            return 'sleeve'
    return None


def classify(point, rig, short_sleeves):
    zone = opening(point, rig, short_sleeves)
    if zone is None:
        raise ValueError('Skin crosses fabric outside the neck and sleeves')
    return zone


def correct(mesh, skin_parts, rig, short_sleeves, *, moving=False):
    """Ease the garment away from exposed skin, preserving the cut and binding."""
    from mathutils import Vector
    from mathutils.bvhtree import BVHTree

    if len(mesh.vertices) > 3500 or len(mesh.loop_triangles) > 6000:
        raise ValueError('Unexpected garment complexity')
    original = [Vector((v.co.x, v.co.z, -v.co.y)) for v in mesh.vertices]
    faces = [tuple(t.vertices) for t in mesh.loop_triangles if t.area > .000006]
    body = surfaces(skin_parts, 2)[1]
    skin = BVHTree.FromPolygons(*body, all_triangles=True)
    fabric = BVHTree.FromPolygons(original, faces, all_triangles=True)
    initial = skin.overlap(fabric)
    if len(initial) > 300:
        raise ValueError('Unexpected garment overlap')
    # First estimate normal clearance at each opening. Carry the strongest
    # constraint across a five-centimetre patch so adjacent loops move
    # together, including duplicates at texture seams.
    seeds = []
    for p in original:
        if opening(p, rig, short_sleeves):
            q, n, _, distance = skin.find_nearest(p)
            amount = .12-(p-q).dot(n)
            if distance <= 1 and amount > 0:
                seeds.append((p, n, amount))
    if len(seeds) > 256:
        raise ValueError('Unexpected seam extent')

    def bell(d, radius):
        return max(0, 1-(d/radius)**2)**2

    # For the short-sleeved fitted top, reduce pointed ridges left by
    # the coarse chest rows. Estimate the surrounding sheet in the front
    # plane. The same point gets the same correction at both UV seams.
    front_panel = []
    if moving and short_sleeves:
        chest_y = rig[8][1] - 0.25 * (rig[8][1] - rig[0][1])
        front_panel = [p for p in original if p.z > 7 and abs(p.x) < 18 and abs(p.y - chest_y) < 17]

    fitted = []
    for p in original:
        peak, normal = 0, Vector()
        for centre, n, amount in seeds:
            weight = max(0, 1-(p-centre).length_squared/25)**3 * amount
            peak = max(peak, weight)
            normal += n*weight
        v = p+normal.normalized()*peak
        if moving:
            # Leave ease below the back of the collar and across the front
            # of the upper leg. These panels sweep across the exposed skin
            # as the neck turns and the thigh flexes. Move both sides of a
            # split together, before the usual overlap and distortion tests.
            x, y, z = p
            neck = rig[3]
            nape = bell(x, 12)*bell(y-neck[1]-1, 6)*bell(z-neck[2]+2, 6)
            # Leave room for the back of the fitted T-shirt to move
            # across the trapezius as the neck settles out of a turn.
            lift = Vector((.018*x, .37, -.24)) if short_sleeves else Vector((.013*x, .27, -.15))
            v += lift*nape
            side = bell(abs(x)-8.5, 5.6)*bell(y-neck[1], 5.4)*bell(z-neck[2], 5)
            v += Vector((.006*x, .16, 0))*side
            # At the front of the neckline ease forward, not up into
            # the throat. Keep both UV copies of the folded rim together.
            collar = bell(x, 10)*bell(y-neck[1]+3.5, 6)*bell(z-neck[2]-7.6, 5)
            v += Vector((.023*x, .03, .18))*collar
            if front_panel and abs(y-chest_y) < 12 and z > 7 and abs(x) < 14:
                span = bell(y-chest_y, 12) * bell(abs(x)-6, 9)
                span *= min(1, ((z-7)/6)**2)
                influence = total = 0
                for q in front_panel:
                    d2 = (q.x-x)**2 + (q.y-y)**2
                    w = max(0, 1-d2/36)**2 * bell(q.z-z, 5)
                    influence += w*(q.z-z)
                    total += w
                v.z += 0.81*span*influence/total
            upper_leg = bell(y-rig[0][1]+13, 11)*bell(abs(x)-7, 12)
            v.z += .21*upper_leg*bell(z-rig[0][2]-10, 9)
        fitted.append(v)
    # A wide cloth triangle can still cut a curved surface between clear
    # vertices. Ease the offending triangles out by at most 0.4 mm per pass.
    for step in range(11):
        updated = BVHTree.FromPolygons(fitted, faces, all_triangles=True)
        hits = skin.overlap(updated)
        if not hits:
            break
        if step == 10 or len(hits) > 300:
            raise ValueError('Unresolved garment interference')
        ids = sorted({v for _, face in hits for v in faces[face]})
        centres = [fitted[i].copy() for i in ids]
        for v in fitted:
            if opening(v, rig, short_sleeves):
                _, n, _, distance = skin.find_nearest(v)
                if distance < 1.25:
                    delta = min((v-p).length_squared for p in centres)
                    v += n*(.04*max(0, 1-delta/5)**2)

    def self_contacts(tree):
        # UV splits may duplicate a vertex on an otherwise shared edge.
        return {(min(i,j),max(i,j)) for i,j in tree.overlap(tree)
                if not {tuple(original[k]) for k in faces[i]} &
                       {tuple(original[k]) for k in faces[j]}}

    existing = self_contacts(fabric)
    if self_contacts(updated)-existing:
        raise ValueError('New garment self-contact')
    shift = max((p-q).length for p,q in zip(original, fitted))
    low, high, alignment = 1, 1, 1
    for i,j,k in faces:
        def normal(points):
            return (points[j]-points[i]).cross(points[k]-points[i]).normalized()
        alignment = min(alignment, normal(original).dot(normal(fitted)))
        for a,b in ((i,j),(j,k),(k,i)):
            ratio = (fitted[a]-fitted[b]).length/(original[a]-original[b]).length
            low, high = min(low, ratio), max(high, ratio)
    if shift > 1.4 or not .75 <= low <= high <= 1.35 or alignment < .85:
        raise ValueError(f'Excessive garment distortion: {shift}, {low}, {high}, {alignment}')
    for vertex, (x,y,z) in zip(mesh.vertices, fitted):
        vertex.co = (x, -z, y)
    mesh.update()
    if [tuple(t.vertices) for t in mesh.loop_triangles if t.area > .000006] != faces:
        raise ValueError('Seam correction changed emitted topology')
    return dict(initialTrianglePairs=len(initial), remainingTrianglePairs=len(hits),
                originalFabricSelfContacts=len(existing), maxShiftCM=shift,
                edgeRatio=[low, high], minimumNormalDot=alignment, passes=step)


def contacts(body, garment, rig, short_sleeves):
    """Trace edges in both directions. Count seam contacts as well as clipping.

    The skin is already masked under the cloth. Testing each edge once bounds
    the number of results even at a folded seam. This is a rest-pose diagnostic,
    not a measure of penetration depth or motion clearance.
    """
    from mathutils import Vector
    from mathutils.bvhtree import BVHTree

    def crossings(source, target):
        tree = BVHTree.FromPolygons(*target, all_triangles=True)
        points, faces = source
        edges = set()
        hits = dict(neck=0, sleeve=0)
        for a, b, c in faces:
            for i, j in ((a, b), (b, c), (c, a)):
                edge = tuple(sorted((points[i], points[j])))
                if edge in edges:
                    continue
                edges.add(edge)
                start, end = map(Vector, edge)
                direction = end-start
                if direction.length:
                    p = tree.ray_cast(start, direction.normalized(), direction.length)[0]
                    if p is not None:
                        hits[classify(p, rig, short_sleeves)] += 1
        if any(hits.values()):
            raise ValueError(f'Remaining skin/garment crossings: {hits}/{len(edges)}')
        return dict(edges=len(edges), crossingEdges=hits)
    return dict(skin=crossings(body, garment), fabric=crossings(garment, body))


def inspect(parts, code, height, rig, detailed=False):
    slots = surfaces(parts, 9 if detailed else 7)
    if detailed:
        # Include the separate distal hand map in final cuff checks.
        points, triangles = slots[1]
        base = len(points)
        points.extend(slots[7][0])
        triangles.extend(tuple(i+base for i in tri) for tri in slots[7][1])
    garment = slots[2]
    shoes = slots[3][0]
    if abs(min(y for _, y, _ in shoes)) > .01:
        raise ValueError('Shoes do not meet the floor')
    positions = sorted(set(garment[0]))
    digest = hashlib.sha256()
    for p in positions:
        digest.update(struct.pack('<3f', *p))
    return dict(cheekFullnessAndAsymmetryMM=CHEEKS[code], uniqueGarmentPositions=len(positions),
                garmentPositionSHA256=digest.hexdigest(), silhouetteCM=envelope(positions, height),
                bindContacts=contacts(slots[1], garment, rig, code.startswith("F")))


def validate_pair(first, second):
    if first['landmarksCM'] != second['landmarksCM'] or first['actor'] != second['actor']:
        raise ValueError('Changing clothes moved the skeleton')
    a, b = first['fit'], second['fit']
    if a['garmentPositionSHA256'] == b['garmentPositionSHA256']:
        raise ValueError('Outfits share geometry')
    if any(len(fit['silhouetteCM']) != 16 or not all(map(math.isfinite, fit['silhouetteCM']))
           for fit in (a,b)):
        raise ValueError('Missing garment measurements')
    delta = max(abs(x-y) for x, y in zip(a['silhouetteCM'], b['silhouetteCM']))
    if not math.isfinite(delta) or delta < .2:
        raise ValueError('Outfit silhouettes differ by less than 2 mm')
