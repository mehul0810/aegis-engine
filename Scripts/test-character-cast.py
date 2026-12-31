"""Exercise Character Lab casting with a local wardrobe. Never opens a window."""
from hashlib import sha256
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def check(demo, wardrobe):
    with tempfile.TemporaryDirectory(prefix="character-cast-") as scratch:
        root = Path(scratch)
        # Layout, focus, asynchronous stepping and visibility are checked
        # even if the caller doesn't want to save panel images.
        env = dict(os.environ)
        env.pop("AEGIS_WEATHER_EVIDENCE_DIR", None)
        no_output = subprocess.run([demo, "--character-lab-design-check", wardrobe / "F00.acl"],
                                   capture_output=True, timeout=120, env=env)
        assert no_output.returncode == 0 and b"design=passed" in no_output.stdout, (
            no_output.stdout[:200], no_output.stderr[:200])

        def run(folder, actor, *options, reject=False):
            before = set(folder.iterdir()) if reject else None
            result = subprocess.run(
                [demo, "--character-lab-design-check", wardrobe / (actor + ".acl"), *map(str, options)],
                capture_output=True, timeout=180, env=dict(os.environ, AEGIS_WEATHER_EVIDENCE_DIR=str(folder)))
            if reject:
                assert result.returncode == 1 and not result.stdout, result.stdout[:100]
                assert b"private-sentinel" not in result.stderr and os.fsencode(root) not in result.stderr
                assert before == set(folder.iterdir())
            else:
                assert result.returncode == 0, (result.returncode, result.stderr[:200])
                assert b"presented=0" in result.stdout
            return result.stdout.decode()

        def cast(name, subject, seed, first, count, *extra):
            folder = root / name
            folder.mkdir()
            report = run(folder, subject, "--cast", seed, first, count, *extra)
            assert f"cast=v1 first={first} count={count} " in report
            output = folder / f"Cast-{subject}-{seed}-{first}"
            assert list(folder.iterdir()) == [output]
            manifest = json.loads((output / "cast.json").read_bytes())
            assert manifest["version"] == 1 and manifest["seed"] == str(seed) and manifest["first"] == str(first)
            assert len(manifest["actors"]) == count and len(list(output.iterdir())) == 2 * count + 1
            template = manifest["template"]
            assert template["source"] == list(sha256((wardrobe / (subject + ".acl")).read_bytes()).digest())
            assert template["base"] == subject[:3] and template["alternate"] == subject.endswith("-alt")
            rows = []
            for index, actor in enumerate(manifest["actors"]):
                expected = str(first + index)
                assert actor["id"] == expected
                assert actor["project"] == f"Actor-{expected}.character.json"
                assert actor["portrait"] == f"Actor-{expected}.png"
                raw = (output / actor["project"]).read_bytes()
                info = json.loads(raw)
                assert len(raw) <= 16384 and info == dict(template, settings=info["settings"])
                assert all(type(v) is int and 0 < abs(v) <= 100 for v in info["settings"].values())
                image = (output / actor["portrait"]).read_bytes()
                assert struct.unpack_from(">II", image, 16) == (640, 896)
                assert sha256(image).hexdigest() == actor["pngSHA256"]
                rows.append((raw, actor["pngSHA256"]))
            assert len(set(r[0] for r in rows)) == count
            return output, manifest, rows

        out, manifest, people = cast("full", "F00", 70403, 1, 32)
        assert len(set(p[1] for p in people)) == 32
        assert manifest["locked"] == [] and manifest["template"]["settings"] == {}
        settings = [json.loads(p[0])["settings"] for p in people]
        keys = set().union(*(s.keys() for s in settings))
        assert len(keys) == 51
        # Freeze V1's per-actor control mapping independently from PNGs,
        # catalog digests and platform-specific image encoders.
        assert {k: settings[16][k] for k in ("width", "length", "eyeSize", "jaw", "noseWidth",
                                            "shoulders", "waist", "stature", "skin", "hair", "dye")} == {
            "width": -17, "length": 39, "eyeSize": 37, "jaw": 11, "noseWidth": -32,
            "shoulders": 43, "waist": 24, "stature": 30, "skin": -20, "hair": -54, "dye": 27,
        }
        assert all(len({s.get(key, 0) for s in settings}) >= 2 for key in keys)
        assert people[16:20] == cast("later", "F00", 70403, 17, 4)[2]
        assert people[18:19] == cast("single", "F00", 70403, 19, 1)[2]
        assert people[18] != cast("seed", "F00", 70404, 19, 1)[2][0]
        other = cast("alt", "F00-alt", 70403, 19, 1)[2][0]
        assert json.loads(other[0])["settings"] == settings[18]
        assert other[0] != people[18][0] and other[1] != people[18][1]
        high = (1 << 64) - 1
        cast("limit", "M00", high, high - 1, 2)
        cast("zero", "M01-alt", 0, 1, 2)
        print("32 unique projects and portraits, all 51 traits varied, stable after paging and wardrobe change",
              flush=True)

        # Hand-authored points and locks, including a zero setting. Unlocked
        # values must match the same IDs from an unrelated batch exactly.
        template = root / "private-sentinel.character.json"
        pins = {"width": -31, "skin": 24, "hair": 6, "leftJaw.y": 22, "rightJaw.z": -3}
        template.write_text(json.dumps(dict(manifest["template"], settings=dict(pins, waist=100))))
        keep = "width,skin,hair,iris"
        batch, recipe, held = cast("pinned", "F00", 70403, 17, 4, "--from", template, "--keep", keep)
        assert recipe["template"]["settings"] == pins and recipe["locked"] == sorted(keep.split(","))
        for i, actor in enumerate(held):
            wanted = dict(settings[i + 16], **pins)
            wanted.pop("iris", None)
            assert wanted == json.loads(actor[0])["settings"]
        reopened = root / "opened"
        reopened.mkdir()
        log = run(reopened, "M00", "--project", batch / "Actor-19.character.json")
        assert "png=" + held[2][1] in log
        assert sha256((reopened / "reopened.png").read_bytes()).hexdigest() == held[2][1]
        assert {"closed", "expression", "standing", "movement", "environment"}.issubset(
            item.stem for item in reopened.iterdir())
        print("Locked edits, asymmetric points and exact portrait survived a new process and motion checks",
              flush=True)

        denied = root / "denied"
        denied.mkdir()
        for case in [(0, 0, 1), (-1, 1, 2), (" 0", 1, 1), (0, "+1", 2), (0, 1, 0), (0, 1, 33),
                     (0, high, 2), (high+1, 1, 1), (1, high+1, 1), (1, 2, "0"*21), (0, 1, 2, "--keep"),
                     (0, 1, 2, "--keep", "unknown"), (0, 1, 2, "--keep", "iris,iris"),
                     (0, 1, 2, "--keep", "chinDepth,"), (0, 1, 2, "--keep", "leftJaw.y"),
                     (0, 1, 2, "--keep", "jaw", "--keep", "hair"), (0, 1, 2, "--from", template, "--from", template),
                     (0, 1, 2, "--keep", ",".join(sorted(keys))),
                     (0, 1, 32, "--keep", ",".join(sorted(keys - {"skin"})))]:
            run(denied, "F00", "--cast", *case, reject=True)
        run(denied, "F00-alt", "--cast", 1, 2, 1, "--from", template, reject=True)
        changed = json.loads(template.read_bytes())
        changed["source"][0] ^= 1
        template.write_text(json.dumps(changed))
        run(denied, "F00", "--cast", 1, 2, 1, "--from", template, reject=True)
        template.write_bytes(b"{" + b" " * 16384)
        run(denied, "F00", "--cast", 1, 2, 1, "--from", template, reject=True)
        # Refuse an existing real directory, then a dangling destination link.
        before = {p.name: sha256(p.read_bytes()).digest() for p in out.iterdir()}
        run(out.parent, "F00", "--cast", 70403, 1, 2, reject=True)
        assert before == {p.name: sha256(p.read_bytes()).digest() for p in out.iterdir()}
        target = root / "private-sentinel"
        link = denied / "Cast-F00-0-1"
        link.symlink_to(target)
        run(denied, "F00", "--cast", 0, 1, 2, reject=True)
        assert link.is_symlink() and not target.exists()
        run(denied, "F00", "--cast", 0, 3, 2)
        assert sorted(p.name for p in denied.iterdir()) == ["Cast-F00-0-1", "Cast-F00-0-3"]
        print("Invalid IDs, count, locks, collision, stale base, existing cast and link refused. Valid retry passed.")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        raise SystemExit("Use python3 Scripts/test-character-cast.py DEMO DETAILED_WARDROBE")
    check(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
