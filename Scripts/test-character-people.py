"""Local, nonpresenting actor, wardrobe and persistence tests for detailed ACL3 models."""
from bisect import bisect_left, bisect_right
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def read_detailed(pack):
    assert pack.stat().st_size <= 32 << 20
    data = bytearray(pack.read_bytes())
    assert data[:4] == b"ACL3" and sha256(data[:-32]).digest() == data[-32:]
    return data


def parts(data):
    offset = 12 + 27 * 12
    for _ in range(9):
        edge, = struct.unpack_from("<I", data, offset)
        offset += 20 + edge * edge * 4
    for _ in range(data[7]):
        slot, vertices, indices = struct.unpack_from("<III", data, offset)
        offset += 12
        assert 0 < vertices <= 4096 and 0 < indices <= 12288 and indices % 3 == 0
        end = offset + vertices * 52 + indices * 2
        assert end <= len(data) - 32
        yield slot, vertices, indices, offset
        offset = end
    assert offset == len(data) - 32


def check_gaze(pack):
    """Interpolate the pupil on the final packed triangles in bind space."""
    data = read_detailed(pack)
    pivots = [struct.unpack_from("<3f", data, 12 + 12 * j) for j in (11, 21)]
    pitch = {}
    rims = [[], []]
    for slot, vertices, indices, offset in parts(data):
        if slot == 0:
            # The first row in the reserved wet-margin island spans
            # the actual opening. Use the packed lid, not mesh helpers.
            for i in range(vertices):
                x, y, z, u, v = struct.unpack_from("<3f32x2f", data, offset + 52 * i)
                if 974 < 1024 * u < 1011 and abs(1024 * v - 55) < 0.01:
                    rims[int(x < 0)].append((u, x))
        if slot != 4:
            continue
        def vertex(i):
            assert i < vertices
            x, y, z, u, v = struct.unpack_from("<3f32x2f", data, offset + 52 * i)
            return complex(u * 512, v * 512), (x, y, z)

        start = offset + 52 * vertices
        for i in range(start, start + indices * 2, 6):
            (a, p), (b, q), (c, r) = map(vertex, struct.unpack_from("<3H", data, i))
            area = ((b - a).conjugate() * (c - a)).imag
            if abs(area) < 1e-6:
                continue
            for side, centre in enumerate((149 + 362j, 362 + 156j)):
                x = ((centre - a).conjugate() * (c - a)).imag / area
                y = ((b - a).conjugate() * (centre - a)).imag / area
                if min(1 - x - y, x, y) < -1e-6:
                    continue
                dx, dy, dz = (s + (t - s) * x + (u - s) * y - eye
                              for s, t, u, eye in zip(p, q, r, pivots[side]))
                assert 1.0 < dz < 1.5 and abs(math.degrees(math.atan2(dx, dz))) <= 0.35, (pack.name, side, dx)
                pitch[side] = math.degrees(math.atan2(dy, dz))
    assert len(pitch) == 2 and abs(pitch[0] - pitch[1]) <= 0.4, (pack.name, pitch)
    for pivot, rim in zip(pivots, rims):
        assert len(rim) == 55
        middle = 0.5 * (min(rim)[1] + max(rim)[1])
        assert abs(middle - pivot[0]) <= 0.04, (pack.name, middle, pivot[0])


def check_attachments(pack):
    """Every attachment needs a packed triangle with matching weights."""
    data = read_detailed(pack)
    skin, roots = [], []
    for slot, count, indices, offset in parts(data):
        if slot == 6 and count != 3840:
            # Except for the fitted brow hairs, this slot contains only
            # 17-pair scalp ribbons. A residual atlas plane casts flecks.
            assert count % 34 == 0 and indices == (count // 34) * 96, (pack.name, count, indices)
        if slot != 0 and (slot, count) not in ((6, 3840), (8, 3264)):
            continue

        def vertex(i):
            v = struct.unpack_from("<6f4B6f", data, offset + i*52)
            weights = {j: w for j, w in zip(v[6:10], v[10:14]) if w}
            return v[:3], weights, v[14:]

        if slot == 0:
            vertices = [vertex(i) for i in range(count)]
            start = offset + count*52
            for i in range(start, start + indices*2, 6):
                tri = [vertices[j] for j in struct.unpack_from("<3H", data, i)]
                if not all(.948 < u < .989 and .052 < v < .135 for _, _, (u, v) in tri):
                    skin.append(tri)
        else:
            size = 8 if slot == 6 else 12
            for i in range(0, count, size):
                # Lashes are rooted at the first pair. A brow hair tracks
                # the skin below all four stations along the arc.
                for k in range(4 if slot == 6 else 1):
                    j = i+2*k
                    a, row, _ = vertex(j)
                    b, other, _ = vertex(j+1)
                    assert row == other
                    p = [(a+c)*.5 for a, c in zip(a, b)]
                    if slot == 8:
                        # Undo just the lash's sub-millimetre embed in the lid.
                        p[1] -= .003 if (i // size) % 136 < 91 else -.005
                        p[2] += .005
                    else:
                        n = struct.unpack_from("<3f", data, offset+j*52+12)
                        lift = .039*math.sin(math.pi*k/3)+.038*k/3
                        p = [q-lift*h for q, h in zip(p, n)]
                    roots.append((tuple(p), row))

    assert len(roots) == 4*480+272
    # Bound the search to nearby roots. Distances are in centimetres.
    ordered = sorted(roots, key=lambda item: item[0][0])
    xs = [p[0] for p, _ in ordered]
    pending = set(range(len(ordered)))

    def supports(p, row, tri, axes):
        (a, ra, _), (b, rb, _), (c, rc, _) = tri
        i, j = axes
        def area(u, v):
            return (u[i]-a[i])*(v[j]-a[j]) - (u[j]-a[j])*(v[i]-a[i])
        det = area(b, c)
        if abs(det) < 1e-7:
            return False
        s, t = area(p, c)/det, area(b, p)/det
        r = 1 - s - t
        if min(r, s, t) < -.001 or any(abs(p[k]-(r*a[k]+s*b[k]+t*c[k])) > .0001 for k in range(3)):
            return False
        return all(abs(row.get(k, 0) - (r*ra.get(k, 0)+s*rb.get(k, 0)+t*rc.get(k, 0))) < .001
                   for k in row.keys() | ra.keys() | rb.keys() | rc.keys())

    for tri in skin:
        x, y, z = zip(*(v[0] for v in tri))
        low = bisect_left(xs, min(x) - .0001)
        high = bisect_right(xs, max(x) + .0001)
        if low == high:
            continue
        lower, upper = min(y) - .0001, max(y) + .0001
        near, far = min(z) - .0001, max(z) + .0001
        for index in range(low, high):
            p, row = ordered[index]
            if index in pending and lower <= p[1] <= upper and near <= p[2] <= far:
                if any(supports(p, row, tri, axes) for axes in ((0, 1), (1, 2), (2, 0))):
                    pending.remove(index)
    assert not pending, (pack.name, len(pending), "missing brow or lash attachment")


def marked_globe(pack):
    """Replace just the eye chart in this synthetic ACL3 copy."""
    data = read_detailed(pack)
    offset = 12 + 27 * 12
    for _ in range(4):
        edge, = struct.unpack_from('<I', data, offset)
        offset += 20 + edge * edge * 4
    edge, = struct.unpack_from('<I', data, offset)
    assert edge == 512
    offset += 20
    data[offset:offset+edge*edge*4] = b'\x01\x0A\xff\x0d' * (edge * edge)
    data[-32:] = sha256(data[:-32]).digest()
    return data


def crossed_ribbons(pack):
    """Link two scalp strips without invalidating the base ACL3 mesh."""
    data = read_detailed(pack)
    for slot, vertices, _, offset in parts(data):
        if slot == 6 and vertices == 4080:
            offset += vertices * 52
            assert struct.unpack_from("<6H", data, offset) == (0, 1, 2, 2, 1, 3)
            struct.pack_into("<H", data, offset + 4, 34)
            data[-32:] = sha256(data[:-32]).digest()
            return data
    raise AssertionError("missing detailed groom")


def check(demo, wardrobe):
    for code in ("F00", "M00", "M01"):
        for outfit in ("", "-alt"):
            pack = wardrobe / (code + outfit + ".acl")
            check_gaze(pack)
            check_attachments(pack)
    print("Pupil centres, 1,920 brow samples and 272 lash roots checked on each of six restyle packs.", flush=True)
    with tempfile.TemporaryDirectory(prefix="character-people-") as temp:
        root = Path(temp)
        serial = 0

        def run(subject, *args, reject=False, models=wardrobe, controls=False):
            nonlocal serial
            serial += 1
            out = root / str(serial)
            out.mkdir()
            route = "--character-lab-controls" if controls else "--character-lab-design-check"
            cmd = [demo, route, models / (subject + ".acl"), *map(str, args)]
            p = subprocess.run(cmd, capture_output=True, timeout=180,
                               env=dict(os.environ, AEGIS_WEATHER_EVIDENCE_DIR=str(out)))
            if reject:
                assert p.returncode == 1 and not p.stdout and not list(out.iterdir()), (serial, p.returncode)
                assert b"private-sentinel" not in p.stderr and os.fsencode(root) not in p.stderr
                return
            marker = b"native-window=not-opened" if controls else b"presented=0"
            assert p.returncode == 0 and marker in p.stdout, (serial, p.stdout[:150], p.stderr[:100])
            if not controls and "--project" in args:
                assert b"browAnchors=1920" in p.stdout, (serial, subject, p.stdout[:150])
            return out

        def cast(code="F00", start=1, count=4, seed=70403, extra=()):
            out = run(code, "--people", seed, start, count, *extra)
            folder = out / f"People-{code}-{seed}-{start}"
            assert list(out.iterdir()) == [folder]
            manifest = json.loads((folder / "cast.json").read_bytes())
            assert (manifest["version"], manifest["seed"], manifest["first"]) == (2, str(seed), str(start))
            assert len(manifest["actors"]) == count
            if count > 1:
                related = "family" in manifest["population"]
                separation = manifest["separation"]
                assert separation["minimumRMSMicrometers"] >= (650 if related else 1500)
                assert 2 <= separation["minimumChangedRegions"] <= 5
            else:
                assert "separation" not in manifest
            expected = list(sha256((wardrobe / (code + ".acl")).read_bytes()).digest())
            rows = []
            for i, actor in enumerate(manifest["actors"], start):
                assert actor["id"] == str(i)
                assert (actor["portrait"], actor["project"]) == (f"Actor-{i}.png", f"Actor-{i}.character.json")
                portrait = (folder / actor["portrait"]).read_bytes()
                assert sha256(portrait).hexdigest() == actor["pngSHA256"]
                row = json.loads((folder / actor["project"]).read_bytes())
                assert row["source"] == expected and row["base"] == code[:3] and row["version"] == 2
                assert row["alternate"] == code.endswith("-alt")
                settings = row["settings"]
                assert 18 <= settings.get("age", 0) + 25 <= 80
                assert 0 <= settings.get("hairstyle", 0) <= 8
                assert all(type(v) is int and 0 < abs(v) <= 100 for v in settings.values())
                rows.append((settings, actor["pngSHA256"]))
            assert len(set(p[1] for p in rows)) == count
            return folder, manifest, rows

        def mapping(rows):
            # Lock the V2 identities without relying on a particular GPU,
            # pack encoding, source path or dictionary iteration order.
            data = json.dumps([s for s, _ in rows], sort_keys=True, separators=(",", ":"))
            return sha256(data.encode("ascii")).hexdigest()

        folder, manifest, people = cast(count=32)
        assert mapping(people) == "fd9fe9c2d34537d23089ffe9ed26ddb064eaee7403a44175dc5b32bab4464ea6"
        assert manifest["population"] == dict(region="mixed", youngest=20, oldest=65, exposure=0, palette=0, length=0)
        keys = set().union(*(s.keys() for s, _ in people))
        assert len(keys) == 86
        assert all(len({s.get(k, 0) for s, _ in people}) > 1 for k in keys)
        assert {s["hairstyle"] for s, _ in people} == set(range(1, 9))
        # The original selection gave all four of these unrelated adults
        # maximum mouth width and long noses even with a high overall score.
        for trait in ("lipWidth", "noseLength"):
            group = [actor.get(trait, 0) for actor, _ in people[8:12]]
            assert max(group) - min(group) >= 22, (trait, group)
        # A high jaw angle, broad cheekbones and negative jaw width
        # used to combine into a sharply pinched lower face. Exercise
        # a second world without constraining hand-edited values.
        slim = cast("M00", start=13, count=1, seed=853001)[2][0][0]
        assert slim["jaw"] >= -17 and slim["lipHeight"] >= -35
        thin = cast("F00", start=7, count=1, seed=853001)[2][0][0]
        assert thin["corners"] <= 20
        # The spacing between the eyes and resting mouth of 10 and 17
        # used to coincide at this camera despite their different jaws.
        page = cast("M00", start=10, count=8, seed=853001)[2]
        left, right = page[0][0], page[-1][0]
        changes = (abs(left.get(k, 0) - right.get(k, 0))
                   for k in ("opening", "eyeHeight", "eyeSize", "eyeDepth", "browHeight"))
        assert sum(change >= 25 for change in changes) >= 2

        def vertical_span(person):
            # Higher sockets and a longer head move the mouth farther
            # from the eye. A raised mouth shortens that separation.
            return person.get("eyeHeight", 0) + person.get("length", 0) - person.get("lipHeight", 0)

        assert abs(vertical_span(left) - vertical_span(right)) >= 24
        assert people[16:20] == cast(start=17)[2]
        assert people[18:19] == cast(start=19, count=1)[2]
        assert people[30:] + cast(start=33, count=2)[2] == cast(start=31)[2]
        high = 2**64 - 1
        # The last block has 31 positions. Do not wrap to actor zero
        # when considering later neighbours for a single selection.
        last = cast("M00", start=high - 3, seed=high, extra=("--family", high))[2]
        assert mapping(last) == "dd2eb63803429af32a14883f9d9f02fe3793d6fd316c3c5854833f606e94e212"
        assert last[-1:] == cast("M00", start=high, count=1, seed=high, extra=("--family", high))[2]
        assert last == cast("M00", start=high - 31, count=32, seed=high, extra=("--family", high))[2][-4:]
        for code in ("F00", "M00", "M01"):
            a, b = cast(code)[2], cast(code + "-alt")[2]
            for (settings, portrait), (other, changed) in zip(a, b):
                assert settings == other and portrait != changed
        print("Three bases and two wardrobes. All 86 controls sampled, eight hairstyles, stable paging and IDs.",
              flush=True)

        def difference(a, b):
            return {k for k in a.keys() | b.keys() if a.get(k, 0) != b.get(k, 0)}

        def compare(other):
            return set().union(*(difference(a, b) for (a, _), (b, _) in zip(people, other)))

        # Named style palettes have no path into head or body structure.
        _, reference, _ = cast()
        _, meta, coast = cast(extra=("--region", "coast"))
        assert meta["separation"] == reference["separation"]
        assert meta["population"] == dict(region="coast", youngest=20, oldest=65, exposure=55, palette=-35, length=15)
        assert compare(coast) == {"wear", "dye", "cut"}
        custom = ("--region", "custom", "--exposure", 55, "--palette", -35, "--length", 15)
        assert cast(extra=custom)[2] == coast
        for years in (18, 25, 45, 72, 80):
            _, aged, adult = cast(extra=("--ages", f"{years}-{years}"))
            assert aged["separation"] == reference["separation"]
            assert compare(adult) == {"age"}
            assert all(settings.get("age", 0) + 25 == years for settings, _ in adult)
        family = ("--family", 77)
        kin = cast(count=12, extra=family)[2]
        assert compare(kin).issuperset({"noseRoot", "opening", "upperLip", "jawAngle", "cheekWidth"})
        assert not compare(kin).intersection({"hairstyle", "cut", "stature", "age", "asymmetry", "lipPress", "bust", "dye"})
        assert cast(start=5, extra=family)[2] == kin[4:8]
        other = cast(count=12, extra=("--family", 78))[2]
        assert all(a != b for a, b in zip(kin, other))
        print("Skin exposure, cut length and fabric palette vary independently of family and age.", flush=True)

        source = folder / "Actor-4.character.json"
        first = run("F00", "--project", source)
        again = run("M01", "--project", source)
        assert (folder / "Actor-4.png").read_bytes() == (first / "reopened.png").read_bytes()
        names = {"reopened", "three-quarter", "closed", "expression", "standing", "movement",
                 "daylight", "interior", "night", "recovery", "environment", "side", "side-body",
                 "eye", "closed-eye", "eye-daylight", "eye-interior", "eye-night", "hairline"}
        assert names <= {p.stem for p in first.iterdir()}
        assert set(p.name for p in first.iterdir()) == set(p.name for p in again.iterdir())
        for item in first.iterdir():
            assert item.read_bytes() == (again / item.name).read_bytes(), item.stem
        assert len({(first / (n + ".png")).read_bytes() for n in names}) == len(names)

        # Coverage belongs to the render session. Reopening a filtered
        # portrait through a different base must use the same setting.
        covered = run("F00", "--lash-coverage", "--people", 70403, 4, 2) / "People-F00-70403-4"
        details = json.loads((covered / "cast.json").read_bytes())
        assert "lashCoverage" not in manifest and details["lashCoverage"] is True
        assert (covered / source.name).read_bytes() == source.read_bytes()
        opened = run("M01", "--lash-coverage", "--project", covered / source.name)
        assert (opened / "reopened.png").read_bytes() == (covered / "Actor-4.png").read_bytes()
        assert (opened / "eye.png").read_bytes() != (first / "eye.png").read_bytes()
        run("F00", "--lash-coverage", "--lash-coverage", "--project", source, reject=True)
        run("F00", "--project", source, "--lash-coverage", reject=True)

        # The native window must open the requested person directly.
        # Use its nonpresenting control route, including a wardrobe change.
        run("F00", "--project", controls=True, reject=True)
        run("F00", "--project", "--lash-coverage", controls=True, reject=True)
        run("F00", "--project", source, "--lash-coverage", controls=True, reject=True)
        missing = root / "private-sentinel-startup.character.json"
        run("M01", "--project", missing, controls=True, reject=True)
        file = json.loads(source.read_bytes())
        missing.write_text(json.dumps(dict(file, settings={"private-sentinel": []})))
        for controls in (True, False):
            run("F00", "--project", missing, controls=controls, reject=True)
        file["alternate"] = True
        missing.write_text(json.dumps(file))
        run("M01", "--lash-coverage", "--project", missing, controls=True, reject=True)
        file["source"] = list(sha256((wardrobe / "F00-alt.acl").read_bytes()).digest())
        missing.write_text(json.dumps(file))
        run("M01", "--lash-coverage", "--project", missing, controls=True)
        print("Direct startup rejects missing or mismatched designs and opens the matching outfit.", flush=True)
        run("F00", "--people", 70403, 4, 2, "--lash-coverage", reject=True)
        print("Filtered lash coverage follows portrait exports and reopen without changing the actor.", flush=True)

        # Locked zero, exact age, style and hand-sculpted feature travel
        # together without changing any other deterministic random stream.
        template = root / "private-sentinel.character.json"
        base = json.loads(source.read_bytes())
        overrides = {"age": 47, "bust": -25, "hairstyle": 2, "leftJaw.y": -17, "lipPress": 64}
        template.write_text(json.dumps(dict(base, settings=overrides)))
        locks = "age,bust,hairstyle,opening,lipPress"
        locked = cast(extra=("--from", template, "--keep", locks, "--ages", "18-18"))[2]
        for (edited, _), (original, _) in zip(locked, people):
            expected = dict(original, **overrides)
            expected.pop("opening", None)
            assert edited == expected

        # Before the split-edge fix, a subdivided cheek triangle
        # collapsed when fitting this legacy face to a restyle pack.
        for code in ("F00", "F00-alt"):
            legacy = run(code, "--cast", 853001, 17, 1, "--keep",
                         "stature,shoulders,chest,waist,hips,depth,thighs,calves,neck,"
                         "skin,warmth,flush,iris,irisLight,hair,hairWarmth,volume,outfit,dye")
            old = legacy / f"Cast-{code}-853001-17"
            actor = json.loads((old / "Actor-17.character.json").read_bytes())
            assert actor["version"] == 1 and actor["settings"]["eyeTilt"] == -33
            assert (old / "Actor-17.png").is_file()

        # The lining of the curls flattened a fold. At the crown a
        # swept guide doubled back on itself. Both failed export.
        for seed, first, style in ((220219, 24, 5), (902649, 70, 2)):
            ordinary = cast("M00", start=first, count=1, seed=seed)[2][0][0]
            changed = cast("M00-alt", start=first, count=1, seed=seed)[2][0][0]
            assert ordinary == changed and ordinary["hairstyle"] == style

        # Paging from an edited sculpt used to collapse a triangle in
        # the cap under the rounded curls. Retain the ID in both outfits.
        complexion = dict(skin=70, warmth=-19, flush=-28, age=3, wear=21, freckles=-17,
                          marks=-85, fineLines=20)
        # Also keep the cap fit that originally triggered this case
        # independent of changes to the portrait selection score.
        cap = dict(width=-44, temples=42, length=36, forehead=36, browHeight=-33,
                   browArch=19, browRidge=46, jaw=-22, jawAngle=15, chinDepth=35, chinLength=-1,
                   chinWidth=21, cheeks=-30, cheekWidth=-1, cheekHeight=36, eyeDepth=-19,
                   eyeGap=37, eyeHeight=-26, eyeTilt=27, eyeSize=2, opening=-25, socketFold=31,
                   browLength=-29, browMass=-2, browSlant=34, asymmetry=34, earSpread=-9,
                   earHeight=11, earSize=34, bridge=-22, noseRoot=13, noseWidth=48,
                   noseLength=15, tipDepth=-27, tipLift=46, tipWidth=18, lipHeight=0,
                   upperLip=23, lowerLip=49, lipWidth=26, corners=22, cupid=-42, lipDepth=-4)
        fits = []
        for code in ("M01", "M01-alt"):
            pack = wardrobe / (code + ".acl")
            settings = {**complexion, "leftJaw.y": 14}
            template.write_text(json.dumps(dict(base, base="M01", alternate=code.endswith("-alt"),
                                                source=list(sha256(pack.read_bytes()).digest()), settings=settings)))
            edited, _ = cast(code, start=24, count=1, seed=0,
                             extra=("--from", template, "--keep", ",".join(complexion)))[2][0]
            assert edited["hairstyle"] == 8 and settings.items() <= edited.items()
            fits.append(edited)
            template.write_text(json.dumps(dict(base, base="M01", alternate=code.endswith("-alt"),
                                                source=list(sha256(pack.read_bytes()).digest()),
                                                settings={**settings, **cap})))
            retained = cast(code, start=24, count=1, seed=0,
                            extra=("--from", template, "--keep", ",".join({**complexion, **cap})))[2][0][0]
            assert retained == {k: v for k, v in {**edited, **cap}.items() if v}
        assert fits[0] == fits[1]

        for change in ({"age": -8}, {"age": 56}, {"hairstyle": 9}, {"hairstyle": -1}, {"eyeFinish": -1},
                       {"browSlant": 101}, {"lipPress": -101}, {"bust": -101}, {"age": 1.5}, {"unrecognized": 1}):
            template.write_text(json.dumps(dict(base, settings=change)))
            run("F00", "--project", template, reject=True)
        for bad in (dict(base, version=1), dict(base, version=20), dict(base, source=[0] * 32)):
            template.write_text(json.dumps(bad))
            run("F00", "--project", template, reject=True)
        for options in (("--region", "private-sentinel"), ("--region", "city", "--region", "city"),
                        ("--ages", "17-21"), ("--ages", "80-81"), ("--ages", "40-30"),
                        ("--ages", "20--50"), ("--exposure", 101), ("--palette", -101), ("--length", 500),
                        ("--family", 0), ("--family", high + 1), ("--family", "-1"),
                        ("--keep", "age,age"), ("--keep", ",".join(sorted(keys - {"cut", "dye", "lipPress"})))):
            run("F00", "--people", 0, 1, 2, *options, reject=True)
        # A change restricted to one feature can be useful when editing
        # an actor but cannot establish a group of unrelated actors.
        for free in ({"lipHeight", "lipWidth", "lowerLip", "upperLip", "age", "dye"},
                     {"skin", "hair", "warmth", "dye", "hairstyle", "bust", "age"}):
            run("F00", "--people", 70403, 1, 4, "--keep", ",".join(sorted(keys - free)), reject=True)
        run("F00", "--cast", 1, 1, 2, "--from", source, reject=True)
        run("F00", "--cast", 1, 1, 2, "--keep", "opening", reject=True)
        # An edit can open the lids more than the original one-centimetre
        # controls can close. Change the globe texture alone. It must show
        # in both views at rest and be completely hidden at the blink.
        marker = root / "globe"
        marker.mkdir()
        for code in ("F00", "M00", "M01"):
            pack = wardrobe / (code + ".acl")
            probe = marker / pack.name
            probe.write_bytes(marked_globe(pack))
            cases = [dict(opening=78, eyeSize=60, socketFold=-25),
                     dict(eyeHeight=-28, length=41, browHeight=-22, opening=33, eyeSize=26,
                          eyeDepth=25, irides=28, limbus=14, eyeFinish=100),
                     dict(opening=-64, eyeSize=-38, socketFold=40, eyeFinish=65),
                     dict(browLength=100)]
            if code == "M01":
                # Strong brow sculpt that buried 15 shafts on the first
                # fitted M01 cast. Check the eye controls on this shape too.
                cases.append(dict(browArch=40, browMass=62, browHeight=5, browRidge=21,
                                  browLength=8, browSlant=28, eyeHeight=52, eyeDepth=-31,
                                  socketFold=18, opening=14, asymmetry=20, length=-28))
                # Previously the cheek crossed the sclera below the lid.
                # Retain the original combination across sampler revisions.
                cases.append(dict(age=6, asymmetry=19, bridge=13, browArch=-46, browHeight=-4,
                                  browLength=33, browMass=76, browRidge=-41, browSlant=12,
                                  cheekHeight=20, cheekWidth=-38, cheeks=-34, eyeDepth=11,
                                  eyeGap=-37, eyeHeight=-26, eyeSize=-5, eyeTilt=23, length=-43,
                                  noseRoot=4, opening=-8, socketFold=36, temples=-14, width=-9))
            for settings in cases:
                folders = []
                for model in (pack, probe):
                    row = dict(base, base=code, source=list(sha256(model.read_bytes()).digest()), settings=settings)
                    template.write_text(json.dumps(row))
                    folders.append(run(code, "--project", template, models=model.parent))
                for key in ("reopened", "eye", "closed", "closed-eye"):
                    before, after = ((f / (key + ".png")).read_bytes() for f in folders)
                    assert (before == after) == key.startswith("closed"), (code, settings, key)
        print("Eye chart visible on opening, occluded at full closure in both views.", flush=True)

        # A fitted pack can reopen an original project without opting
        # into new eye mechanics. Pigment controls must not change blink
        # travel, even at the first step off a V1 actor.
        old = run("M01", "--cast", 916, 33, 4) / "Cast-M01-916-33"
        original = json.loads((old / "Actor-35.character.json").read_bytes())
        assert original["version"] == 1
        shutter = None
        fronts = set()
        for edit in ({}, {"irides": 1}, {"limbus": 1}, {"eyeFinish": 1},
                     {"eyeFinish": 25}, {"eyeFinish": 50}, {"eyeFinish": 75}, {"eyeFinish": 100}):
            row = dict(original, settings=dict(original["settings"], **edit), version=2 if edit else 1)
            template.write_text(json.dumps(row))
            shot = run("M01", "--project", template)
            frame = (shot / "reopened.png").read_bytes()
            closed = (shot / "closed.png").read_bytes()
            if not edit:
                assert frame == (old / "Actor-35.png").read_bytes()
                shutter = closed
            assert closed == shutter, edit
            if not edit or edit.get("eyeFinish", 0) >= 25:
                fronts.add(sha256(frame).digest())
        assert len(fronts) == 5
        print("Five eye finishes on the same actor. Identical closed eyes, distinct open portraits.", flush=True)

        # Mesh indices can all be in range yet connect unrelated guides.
        # Fitting a different haircut must reject this before publication.
        broken = root / "private-sentinel"
        broken.mkdir()
        (broken / "F00.acl").write_bytes(crossed_ribbons(wardrobe / "F00.acl"))
        run("F00", "--cast", 70403, 1, 1, models=broken)
        run("F00", "--people", 70403, 1, 1, models=broken, reject=True)
        assert cast(count=4)[2] == people[:4]
        print("Exact repeat after reopen, pose and light changes. Locks, malformed inputs and valid recovery passed.")


if __name__ == "__main__":
    if len(sys.argv) != 3 or not __debug__:
        raise SystemExit("Use python3 Scripts/test-character-people.py DEMO ACL3_WARDROBE")
    check(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
