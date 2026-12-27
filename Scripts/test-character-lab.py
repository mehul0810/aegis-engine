"""Black-box checks for a locally cooked Character Lab catalog. Never opens a window."""
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check_skin_seams(path):
    """Skin vertices shared across the portrait and body maps must shade alike."""
    if path.stat().st_size > 32 << 20:
        raise ValueError("Oversized lab fixture")
    data = path.read_bytes()
    if len(data) < 336 or data[:4] not in (b"ACL2", b"ACL3") or not 7 <= data[7] <= 24:
        raise ValueError("Invalid lab fixture")
    offset = 12 + 27 * 12
    detail = data[:4] == b"ACL3"
    for _ in range(9 if detail else 7):
        (edge,) = struct.unpack_from("<I", data, offset)
        if edge > 1024:
            raise ValueError("Oversized texture")
        offset += 20 + edge * edge * 4
    surfaces = {0: {}, 1: {}, 7: {}}
    hand_joints = set()
    nail_tiles = set()
    lashes = 0
    for _ in range(data[7]):
        slot, vertices, indices = struct.unpack_from("<3I", data, offset)
        offset += 12
        if vertices > 4096 or indices > 12288:
            raise ValueError("Oversized mesh")
        if slot in surfaces:
            for i in range(vertices):
                v = struct.unpack_from("<6f4B4f", data, offset + 52 * i)
                surfaces[slot][v[:3]] = v[3:]
                if slot == 7:
                    hand_joints.update(j for j, w in zip(v[6:10], v[10:]) if w > 0)
                    u, t = struct.unpack_from("<2f", data, offset + 52 * i + 44)
                    if t < .5:
                        nail_tiles.add((int(u * 1024 // 204), int(t * 1024 // 240)))
        if slot == 8:
            # Preserve the earlier four-section pair. The finer cook
            # has six sections and a dedicated tile for each nail.
            stride = {(1584, 3564): 8, (3264, 8160): 12}.get((vertices, indices))
            if not stride or lashes:
                raise ValueError("Invalid eyelash topology")
            for i in range(0, vertices, stride):
                rows = [data[offset+52*k+24:offset+52*k+44] for k in range(i, i+stride)]
                if len(set(rows)) != 1:
                    raise ValueError("Detached eyelash")
                lashes += 1
        offset += 52 * vertices + 2 * indices
    if detail and (hand_joints != {9, 10, 19, 20} or lashes not in (198, 272)):
        raise ValueError("Invalid hand islands or missing lashes")
    if lashes == 272 and nail_tiles != {(i, j) for i in range(5) for j in range(2)}:
        raise ValueError("Missing distal UV chart")
    body = surfaces[1]
    for slot in ([0, 7] if detail else [0]):
        other = surfaces[slot]
        shared = other.keys() & body.keys()
        if not shared or any(
                other[p][3:] != body[p][3:] or
                not sum(a*b for a, b in zip(other[p][:3], body[p][:3])) >= .999 for p in shared):
            raise ValueError(f"Discontinuous skin weights or normals in {path.name}")


def verify(demo, directory):
    manifest = directory / "catalog.json"
    first = directory / "M00.acl"
    if manifest.stat().st_size > 1 << 20 or first.stat().st_size > 32 << 20:
        raise ValueError("Oversized catalog or fixture")
    catalog = json.loads(manifest.read_text())
    source = first.read_bytes()
    detail = source[:4] == b"ACL3"
    expected = {f"{base}{i:02d}" for base in "MF" for i in range(1 if detail else 11)}
    assert set(catalog) == expected
    assert len({entry["sha256"] for entry in catalog.values()}) == len(expected)

    def check(path, valid):
        p = subprocess.run([demo, "--character-lab-check", path], timeout=60, capture_output=True)
        if valid:
            if p.returncode or b"loop=matched" not in p.stdout:
                raise RuntimeError((path.name, p.returncode, p.stderr[:300]))
            print(p.stdout.decode().strip(), flush=True)
        elif p.returncode != 1 or b"invalidPack" not in p.stderr or p.stdout:
            raise RuntimeError(("unexpected rejection", path.name, p.returncode, p.stderr[:300]))

    os.environ.pop("AEGIS_WEATHER_EVIDENCE_DIR", None)
    # Conflicting or repeated framings must fail before emitting pixels.
    for flags in [("--eye", "--hand"), ("--portrait", "--hairline"),
                  ("--eye", "--fingertips"), ("--hairline", "--hairline"),
                  ("--gaussian-resolve", "--gaussian-resolve"), ("--lash-coverage", "--lash-coverage")]:
        p = subprocess.run([demo, "--character-lab-check", first, *flags], timeout=30, capture_output=True)
        if not p.returncode or p.stdout or b"Usage:" not in p.stderr:
            raise RuntimeError(("ambiguous framing accepted", flags, p.returncode, p.stderr[:150]))
    for mode in ("--eye", "--hairline", "--fingertips"):
        p = subprocess.run([demo, "--character-lab-check", first, mode], timeout=60, capture_output=True)
        if detail:
            if p.returncode or b"loop=matched" not in p.stdout:
                raise RuntimeError((mode, p.returncode, p.stderr[:150]))
        elif p.returncode != 1 or p.stdout or b"invalidPose" not in p.stderr:
            raise RuntimeError(("unsupported close-up", mode, p.returncode, p.stderr[:150]))
    # Compare the same moving eyelids, including the actual captured files.
    # A matching mode label alone cannot tell if the draw used the filter.
    with tempfile.TemporaryDirectory() as folder:
        env = dict(os.environ, AEGIS_WEATHER_EVIDENCE_DIR=folder)
        shot = [demo, "--character-lab-check", first, "--eye" if detail else "--portrait"]
        box = subprocess.run(shot, timeout=60, capture_output=True, env=env, check=True)
        p = subprocess.run([*shot, "--lash-coverage"], timeout=60, capture_output=True, env=env)
        if detail:
            if p.returncode or b"coverage=lashes loop=matched" not in p.stdout:
                raise RuntimeError(("missing lash coverage", p.returncode, p.stderr[:150]))
            for tick in (0, 12, 42, 68):
                stem = Path(folder) / f"M00-eye-{tick}"
                if stem.with_suffix(".png").read_bytes() == stem.with_name(stem.name + "-lashes.png").read_bytes():
                    raise RuntimeError(("unchanged lash coverage", tick))
        elif p.returncode != 1 or p.stdout or b"invalidPose" not in p.stderr:
            raise RuntimeError(("unsupported lash coverage", p.returncode, p.stderr[:150]))
        p = subprocess.run([*shot, "--gaussian-resolve"], timeout=60, capture_output=True, env=env)
        if detail and b"samples=4 loop=matched" in box.stdout:
            if p.returncode or b"samples=4 filter=gaussian loop=matched" not in p.stdout:
                raise RuntimeError(("missing filtered resolve", p.returncode, p.stderr[:150]))
            for tick in (0, 12, 19, 42, 68):
                stem = Path(folder) / f"M00-eye-{tick}"
                if stem.with_suffix(".png").read_bytes() == stem.with_name(stem.name + "-gaussian.png").read_bytes():
                    raise RuntimeError(("unchanged filtered eye capture", tick))
        elif b"samples=1 loop=matched" not in box.stdout or p.returncode != 1 or p.stdout or b"unavailable" not in p.stderr:
            raise RuntimeError(("unsupported filter accepted", p.returncode, p.stderr[:150]))
        else:
            print("Direct rendering only. Explicit Gaussian resolve rejected.", flush=True)
    print("Verified three close-ups, rejected duplicate flags and checked filter selection.", flush=True)
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "invalid.acl"
        path.write_bytes(source[:-1])
        check(path, False)
        broken = bytearray(source[:-32])
        # A valid checksum must not excuse a malformed mesh or a bad landmark.
        invalid = [(7, "B", 25), (12, "f", float("nan")), (336, "I", 65535)]
        if detail:
            invalid.extend([(6, "B", ord("1")), (3, "B", ord("2")), (336, "I", 512)])
        for offset, fmt, value in invalid:
            changed = broken.copy()
            struct.pack_into("<" + fmt, changed, offset, value)
            path.write_bytes(changed + hashlib.sha256(changed).digest())
            check(path, False)
        print(f"Rejected {len(invalid) + 1} invalid fixtures before recovery.", flush=True)
    for code, entry in catalog.items():
        path = directory / (code + ".acl")
        if path.stat().st_size > 32 << 20:
            raise ValueError("Oversized lab fixture")
        with path.open("rb") as stream:
            assert stream.read(7) == (b"ACL3" if detail else b"ACL2") + code.encode()
            stream.seek(0)
            check_sum = hashlib.sha256()
            for block in iter(lambda: stream.read(65536), b""):
                check_sum.update(block)
            assert check_sum.hexdigest() == entry["sha256"]
        check(path, True)
        check_skin_seams(path)


if __name__ == "__main__":
    verify(*map(Path, sys.argv[1:]))
